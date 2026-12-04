-- PostgreSQL 18. Минимальная схема и запросы на каждом из восьми шардов.
-- Каждый SELECT <функция>(...) выполняется одной транзакцией с autocommit.
-- Запись подтверждается после синхронного COMMIT. API валидирует тела, роль,
-- владельца партии, соответствие слота маршруту и срок действия UUIDv7.
-- Роли БД раздельные: API, worker (finish_photo), relay, read-only rebuild.

CREATE TABLE listings (
    id text PRIMARY KEY,
    owner_id uuid NOT NULL,
    title varchar(120) NOT NULL,
    description varchar(4000) NOT NULL,
    category_id integer NOT NULL CHECK (category_id > 0),
    city_id integer NOT NULL CHECK (city_id > 0),
    price_kopecks bigint NOT NULL CHECK (price_kopecks BETWEEN 0 AND 1000000000000),
    contact varchar(256) NOT NULL,
    withdrawn boolean NOT NULL DEFAULT false,
    blocked boolean NOT NULL DEFAULT false,
    block_reason varchar(512),
    photo_ids text[] NOT NULL CHECK (cardinality(photo_ids) <= 10),
    version bigint NOT NULL DEFAULT 1,
    edit_version bigint NOT NULL DEFAULT 1,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (blocked = (block_reason IS NOT NULL))
);
CREATE INDEX listings_owner_cursor_idx ON listings (owner_id, id DESC);

CREATE TABLE photos (
    id text PRIMARY KEY,
    owner_id uuid NOT NULL,
    batch_id text NOT NULL,
    slot smallint NOT NULL CHECK (slot BETWEEN 1 AND 10),
    expires_at timestamptz NOT NULL,
    size_bytes integer NOT NULL CHECK (size_bytes BETWEEN 1 AND 5242880),
    sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    content_type text NOT NULL CHECK (content_type IN ('image/jpeg', 'image/png', 'image/webp')),
    listing_id text REFERENCES listings(id),
    status text NOT NULL DEFAULT 'reserved' CHECK (status IN ('reserved', 'processing', 'ready', 'failed')),
    accepted_at timestamptz,
    accepted_event_id uuid UNIQUE,
    thumb_sha256 bytea CHECK (octet_length(thumb_sha256) = 32),
    card_sha256 bytea CHECK (octet_length(card_sha256) = 32),
    CHECK ((status = 'reserved') = (accepted_event_id IS NULL)),
    CHECK ((status = 'reserved') = (accepted_at IS NULL)),
    CHECK ((status = 'ready') = (thumb_sha256 IS NOT NULL)),
    CHECK ((status = 'ready') = (card_sha256 IS NOT NULL)),
    UNIQUE (batch_id, slot)
);
CREATE INDEX photos_pending_idx ON photos (id) WHERE status = 'processing';

-- #17c. Контур архивирования читает только поля, нужные для сверки копий.
-- Первая сверка читает экспортированный снимок слота по первичному ключу:
-- SELECT id, status, sha256, thumb_sha256, card_sha256 FROM photos
-- WHERE id > $1 AND status <> 'reserved' ORDER BY id LIMIT $2;
-- Маркер контрольной точки: SELECT pg_logical_emit_message(true, 'media-checkpoint', $1::text);
-- Границу ставит COMMIT транзакции маркера, см. recovery-vault.md.
CREATE PUBLICATION backup_photo_changes
FOR TABLE photos (id, status, sha256, thumb_sha256, card_sha256)
WITH (publish = 'insert, update');

CREATE TABLE moderation_log (
    listing_id text NOT NULL REFERENCES listings(id),
    edit_version bigint NOT NULL,
    moderator_id uuid NOT NULL,
    blocked boolean NOT NULL,
    reason varchar(512),
    decided_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (listing_id, edit_version),
    CHECK (blocked = (reason IS NOT NULL))
);

CREATE TABLE command_receipts (
    actor_id uuid NOT NULL,
    action text NOT NULL,
    target text NOT NULL,
    request_key uuid NOT NULL,
    fingerprint text NOT NULL,
    receipt jsonb,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (actor_id, action, target, request_key)
);
CREATE INDEX command_receipts_expiry_idx ON command_receipts (created_at);

CREATE TABLE outbox (
    event_id uuid PRIMARY KEY,
    seq bigint GENERATED ALWAYS AS IDENTITY UNIQUE,
    topic text NOT NULL CHECK (topic IN ('listing.changed.v1', 'photo.accepted.v1')),
    routing_key text NOT NULL,
    payload jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    lease_token uuid,
    lease_until timestamptz,
    published_at timestamptz
);
CREATE INDEX outbox_pending_idx ON outbox (seq) WHERE published_at IS NULL;
CREATE INDEX outbox_published_idx ON outbox (published_at) WHERE published_at IS NOT NULL;

-- Ошибки, которые listing-api переводит в Error HTTP:
-- P1001 = 404 not_found, P1002 = 409 edit_conflict, P1003 = 409 idempotency_conflict,
-- P1004 = 422 invalid_photo_set, P1005 = 410 expired, P1006 = 409 photo_conflict.
-- 08xxx, 57P01 и исчерпание дедлайна = временная недоступность/таймаут.
-- Детерминированные SQLSTATE 22xxx/23xxx на проверенном вводе = 500 с алертом.

CREATE FUNCTION listing_state(item listings) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_object('withdrawn', item.withdrawn, 'blocked', item.blocked,
                              'blockReason', item.block_reason);
$$;

CREATE FUNCTION listing_receipt(item listings, event_id uuid) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_object('listingId', item.id, 'version', item.version,
        'editVersion', item.edit_version, 'state', listing_state(item), 'eventId', event_id);
$$;

CREATE FUNCTION listing_view(item listings) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('listingId', item.id, 'title', item.title,
        'description', item.description, 'categoryId', item.category_id, 'cityId', item.city_id,
        'priceKopecks', item.price_kopecks, 'contact', item.contact, 'version', item.version,
        'photos', COALESCE((SELECT jsonb_agg(jsonb_build_object(
            'photoId', photo.id, 'status', photo.status, 'cardKey', CASE WHEN photo.status = 'ready'
            THEN 'variants/webp-v1/' || photo.id || '/card.webp' END) ORDER BY ids.position)
          FROM unnest(item.photo_ids) WITH ORDINALITY AS ids(id, position)
          JOIN photos AS photo ON photo.id = ids.id), '[]'::jsonb));
$$;

-- #6a S2. Единый снимок PostgreSQL объединяет авторизацию видимости и ответ.
-- Пустой набор становится 404 listing_unavailable. API подписывает cardKey и выдаёт url.
CREATE FUNCTION read_public_listing(listing_id text) RETURNS SETOF jsonb LANGUAGE sql STABLE AS $$
    SELECT listing_view(item) FROM listings AS item
    WHERE item.id = listing_id AND NOT item.withdrawn AND NOT item.blocked;
$$;

-- #6b S3, S4. Пустой набор становится 404.
CREATE FUNCTION read_seller_listing(listing_id text, seller_id uuid) RETURNS SETOF jsonb LANGUAGE sql STABLE AS $$
    SELECT listing_view(item) || jsonb_build_object('editVersion', item.edit_version, 'state', listing_state(item))
    FROM listings AS item WHERE item.id = listing_id AND item.owner_id = seller_id;
$$;

-- #6c S4. 21-я строка нужна, чтобы сформировать nextCursor для страницы в 20 элементов.
CREATE FUNCTION list_seller_listings(seller_id uuid, before_id text) RETURNS SETOF jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('listingId', item.id, 'title', item.title, 'cityId', item.city_id,
        'priceKopecks', item.price_kopecks, 'state', listing_state(item),
        'version', item.version, 'editVersion', item.edit_version)
    FROM listings AS item WHERE item.owner_id = seller_id AND (before_id IS NULL OR item.id < before_id)
    ORDER BY item.id DESC LIMIT 21;
$$;

-- #6d S5. Вызывается после проверки роли moderator. Пустой набор становится 404.
CREATE FUNCTION read_moderation_listing(listing_id text) RETURNS SETOF jsonb LANGUAGE sql STABLE AS $$
    SELECT listing_view(item) || jsonb_build_object('editVersion', item.edit_version, 'state', listing_state(item))
    FROM listings AS item WHERE item.id = listing_id;
$$;

-- Вспомогательные запросы выполняются внутри вызова команды. Конкурентный
-- дубликат ждёт исход транзакции с тем же PK, после чего читает её результат.
CREATE FUNCTION reserve_command(actor uuid, op text, scope text, idem uuid, digest text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE previous command_receipts%ROWTYPE;
BEGIN
    INSERT INTO command_receipts (actor_id, action, target, request_key, fingerprint)
    VALUES (actor, op, scope, idem, digest) ON CONFLICT DO NOTHING;
    IF FOUND THEN RETURN NULL; END IF;

    SELECT * INTO STRICT previous FROM command_receipts
    WHERE (actor_id, action, target, request_key) = (actor, op, scope, idem);
    IF previous.fingerprint <> digest THEN
        RAISE EXCEPTION 'idempotency key already used' USING ERRCODE = 'P1003';
    END IF;
    -- Барьер WAL. Исходная команда могла завершиться локально без подтверждения
    -- синхронной реплики. Повтор подтверждается после собственного COMMIT.
    UPDATE command_receipts SET receipt = previous.receipt
    WHERE (actor_id, action, target, request_key) = (actor, op, scope, idem);
    RETURN previous.receipt;
END;
$$;

CREATE FUNCTION save_receipt(actor uuid, op text, scope text, idem uuid, result jsonb)
RETURNS jsonb LANGUAGE sql AS $$
    UPDATE command_receipts SET receipt = result
    WHERE (actor_id, action, target, request_key) = (actor, op, scope, idem)
    RETURNING receipt;
$$;

CREATE FUNCTION search_projection(item listings) RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN item.withdrawn OR item.blocked THEN jsonb_build_object('visible', false)
    ELSE jsonb_build_object('visible', true, 'title', item.title, 'description', item.description,
        'categoryId', item.category_id, 'cityId', item.city_id, 'priceKopecks', item.price_kopecks,
        'createdAt', item.created_at, 'thumbKey', (
            SELECT 'variants/webp-v1/' || photo.id || '/thumb.webp'
            FROM unnest(item.photo_ids) WITH ORDINALITY AS ids(id, position)
            JOIN photos AS photo ON photo.id = ids.id WHERE photo.status = 'ready'
            ORDER BY ids.position LIMIT 1)) END;
$$;

CREATE FUNCTION enqueue_listing_change(item listings) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE change_id uuid := gen_random_uuid();
BEGIN
    INSERT INTO outbox (event_id, topic, routing_key, payload)
    VALUES (change_id, 'listing.changed.v1', item.id, jsonb_build_object(
        'eventId', change_id, 'schemaVersion', 1, 'occurredAt', clock_timestamp(),
        'listingId', item.id, 'version', item.version, 'projection', search_projection(item)));
    RETURN change_id;
END;
$$;

CREATE FUNCTION photo_accepted_payload(photo photos) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_object('eventId', photo.accepted_event_id, 'schemaVersion', 1,
        'occurredAt', photo.accepted_at, 'photoId', photo.id,
        'objectKey', 'originals/' || photo.id, 'sha256', photo.sha256,
        'sizeBytes', photo.size_bytes, 'recipe', 'webp-v1');
$$;

-- #6e S3, S4. API подставляет ID партии и ID слотов, выданные в слоте продавца.
-- files = [{photoId,sizeBytes,sha256,contentType}] в исходном порядке.
CREATE FUNCTION prepare_photo_batch(seller uuid, idem uuid, digest text, batch text, files jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE result jsonb;
DECLARE expires timestamptz := clock_timestamp() + interval '24 hours';
BEGIN
    result := reserve_command(seller, 'prepare', seller::text, idem, digest);
    IF result IS NOT NULL THEN RETURN result; END IF;

    INSERT INTO photos (id, owner_id, batch_id, slot, expires_at, size_bytes, sha256, content_type)
    SELECT entry->>'photoId', seller, batch, position, expires, (entry->>'sizeBytes')::integer,
           entry->>'sha256', entry->>'contentType'
    FROM jsonb_array_elements(files) WITH ORDINALITY AS f(entry, position);

    SELECT jsonb_build_object('batchId', batch, 'expiresAt', expires, 'slots', jsonb_agg(
        jsonb_build_object('photoId', id, 'uploadPath', '/v1/photo-uploads/' || id) ORDER BY slot))
    INTO result FROM photos WHERE batch_id = batch;
    RETURN save_receipt(seller, 'prepare', seller::text, idem, result);
END;
$$;

-- #6f S3, S4. Пустой набор = 404. Gateway/Go сверяют MIME, длину и SHA-256
-- даже для повтора уже принятого файла. S3 PUT следует только после валидации.
CREATE FUNCTION read_upload_slot(photo_id text, seller_id uuid) RETURNS SETOF photos LANGUAGE sql STABLE AS $$
    SELECT * FROM photos WHERE id = photo_id AND owner_id = seller_id;
$$;

-- #6g S3, S4. Вызывается после подтверждённого PUT или сверки объекта через HEAD.
CREATE FUNCTION accept_photo(photo_id text, seller uuid, checksum text) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE photo photos%ROWTYPE;
BEGIN
    SELECT * INTO photo FROM photos WHERE id = photo_id AND owner_id = seller FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'upload slot not found' USING ERRCODE = 'P1001'; END IF;
    IF photo.sha256 <> checksum THEN RAISE EXCEPTION 'checksum mismatch' USING ERRCODE = 'P1006'; END IF;
    IF photo.status <> 'reserved' THEN
        UPDATE photos SET accepted_at = photo.accepted_at WHERE id = photo_id;
        RETURN photo.accepted_event_id;
    END IF;
    IF photo.expires_at <= clock_timestamp() THEN
        RAISE EXCEPTION 'upload slot expired' USING ERRCODE = 'P1005';
    END IF;
    UPDATE photos SET status = 'processing', accepted_at = clock_timestamp(), accepted_event_id = gen_random_uuid()
    WHERE id = photo_id RETURNING * INTO photo;
    INSERT INTO outbox (event_id, topic, routing_key, payload)
    VALUES (photo.accepted_event_id, 'photo.accepted.v1', photo.id, photo_accepted_payload(photo));
    RETURN photo.accepted_event_id;
END;
$$;

-- Порядок блокировок: переданные photo IDs в порядке id, затем объявление.
-- Привязка постоянна. Удаление фото из объявления исключает ID из photo_ids.
CREATE FUNCTION lock_attachable_photos(seller uuid, target_id text, requested text[])
RETURNS void LANGUAGE plpgsql AS $$
DECLARE checked integer;
BEGIN
    SELECT count(*) INTO checked FROM (
        SELECT id FROM photos WHERE id = ANY(requested) AND owner_id = seller AND status <> 'reserved'
        AND (listing_id = target_id OR (listing_id IS NULL AND expires_at > clock_timestamp()))
        ORDER BY id FOR UPDATE
    ) AS locked;
    IF checked <> cardinality(requested) THEN
        RAISE EXCEPTION 'unavailable or duplicate photo' USING ERRCODE = 'P1004';
    END IF;
END;
$$;

-- #6h S3. draft соответствует ListingDraft. target_id выдаётся один раз для исполнения.
-- При повторе хешируется исходный запрос без выданного сервером ID.
CREATE FUNCTION create_listing(seller uuid, idem uuid, digest text, target_id text, draft jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE result jsonb;
DECLARE item listings%ROWTYPE;
DECLARE requested text[] := ARRAY(SELECT jsonb_array_elements_text(draft->'photoIds'));
BEGIN
    result := reserve_command(seller, 'create', seller::text, idem, digest);
    IF result IS NOT NULL THEN RETURN result; END IF;
    PERFORM lock_attachable_photos(seller, target_id, requested);
    INSERT INTO listings (id, owner_id, title, description, category_id, city_id, price_kopecks, contact, photo_ids)
    VALUES (target_id, seller, draft->>'title', draft->>'description', (draft->>'categoryId')::integer,
            (draft->>'cityId')::integer, (draft->>'priceKopecks')::bigint, draft->>'contact', requested)
    RETURNING * INTO item;
    UPDATE photos SET listing_id = target_id WHERE id = ANY(requested) AND listing_id IS NULL;
    result := listing_receipt(item, enqueue_listing_change(item));
    RETURN save_receipt(seller, 'create', seller::text, idem, result);
END;
$$;

-- #6i S4. draft = NULL для withdraw. Разрешены те же поля, что при создании.
CREATE FUNCTION update_listing(seller uuid, target_id text, idem uuid, digest text,
                               expected bigint, draft jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE result jsonb;
DECLARE item listings%ROWTYPE;
DECLARE requested text[] := ARRAY(SELECT jsonb_array_elements_text(draft->'photoIds'));
BEGIN
    result := reserve_command(seller, 'update', target_id, idem, digest);
    IF result IS NOT NULL THEN RETURN result; END IF;
    IF draft IS NOT NULL THEN PERFORM lock_attachable_photos(seller, target_id, requested); END IF;
    SELECT * INTO item FROM listings WHERE id = target_id AND owner_id = seller FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'own listing not found' USING ERRCODE = 'P1001'; END IF;
    IF item.edit_version <> expected THEN
        RAISE EXCEPTION 'stale edit version' USING ERRCODE = 'P1002', DETAIL = item.edit_version::text;
    END IF;
    IF draft IS NULL THEN
        UPDATE listings SET withdrawn = true, edit_version = edit_version + 1, version = version + 1
        WHERE id = target_id RETURNING * INTO item;
    ELSE
        UPDATE listings SET title = draft->>'title', description = draft->>'description',
            category_id = (draft->>'categoryId')::integer, city_id = (draft->>'cityId')::integer,
            price_kopecks = (draft->>'priceKopecks')::bigint, contact = draft->>'contact', photo_ids = requested,
            edit_version = edit_version + 1, version = version + 1
        WHERE id = target_id RETURNING * INTO item;
        UPDATE photos SET listing_id = target_id WHERE id = ANY(requested) AND listing_id IS NULL;
    END IF;
    result := listing_receipt(item, enqueue_listing_change(item));
    RETURN save_receipt(seller, 'update', target_id, idem, result);
END;
$$;

-- #6j S5. decision_reason = NULL для unblock. API требует причину для block.
CREATE FUNCTION apply_moderation(moderator uuid, target_id text, idem uuid, digest text,
                                 expected bigint, decision_reason text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE result jsonb;
DECLARE item listings%ROWTYPE;
BEGIN
    result := reserve_command(moderator, 'moderate', target_id, idem, digest);
    IF result IS NOT NULL THEN RETURN result; END IF;
    SELECT * INTO item FROM listings WHERE id = target_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'listing not found' USING ERRCODE = 'P1001'; END IF;
    IF item.edit_version <> expected THEN
        RAISE EXCEPTION 'stale edit version' USING ERRCODE = 'P1002', DETAIL = item.edit_version::text;
    END IF;
    UPDATE listings SET blocked = (decision_reason IS NOT NULL), block_reason = decision_reason,
        edit_version = edit_version + 1, version = version + 1
    WHERE id = target_id RETURNING * INTO item;
    INSERT INTO moderation_log (listing_id, edit_version, moderator_id, blocked, reason)
    VALUES (target_id, item.edit_version, moderator, item.blocked, item.block_reason);
    result := listing_receipt(item, enqueue_listing_change(item));
    RETURN save_receipt(moderator, 'moderate', target_id, idem, result);
END;
$$;

-- #8a Relay. Выданная пачка принадлежит конкретному token на 5 с. Другие
-- экземпляры пропускают занятые строки. Порядок доставки между пачками свободный.
CREATE FUNCTION claim_outbox(token uuid) RETURNS TABLE (event_id uuid, topic text, routing_key text, payload jsonb)
LANGUAGE sql AS $$
    WITH next_events AS (
        SELECT candidate.event_id FROM outbox AS candidate
        WHERE candidate.published_at IS NULL AND (candidate.lease_until IS NULL OR candidate.lease_until <= clock_timestamp())
        ORDER BY candidate.seq LIMIT 20 FOR UPDATE SKIP LOCKED
    )
    UPDATE outbox AS message SET lease_token = token, lease_until = clock_timestamp() + interval '5 seconds'
    FROM next_events WHERE message.event_id = next_events.event_id
    RETURNING message.event_id, message.topic, message.routing_key, message.payload;
$$;

-- #8b Relay. При частичном ACK передавать только подтверждённые Kafka event IDs.
CREATE FUNCTION ack_outbox(token uuid, event_ids uuid[]) RETURNS void LANGUAGE sql AS $$
    UPDATE outbox SET published_at = clock_timestamp()
    WHERE event_id = ANY(event_ids) AND lease_token = token AND published_at IS NULL;
$$;

-- #8c Региональное восстановление с пустым Kafka. Пачки по 500 и курсор по ID.
-- Источник — photos, включая задания, которые были старше ретенции outbox.
CREATE FUNCTION requeue_photo_jobs(after_id text) RETURNS text LANGUAGE sql AS $$
    WITH pending AS (
        SELECT photo.* FROM photos AS photo WHERE photo.status = 'processing'
        AND (after_id IS NULL OR photo.id > after_id) ORDER BY photo.id LIMIT 500
    ), replayed AS (
        INSERT INTO outbox (event_id, topic, routing_key, payload)
        SELECT photo.accepted_event_id, 'photo.accepted.v1', photo.id, photo_accepted_payload(photo) FROM pending AS photo
        ON CONFLICT (event_id) DO UPDATE SET published_at = NULL, lease_token = NULL, lease_until = NULL
    )
    SELECT max(pending.id) FROM pending;
$$;

-- #8d Relay. Периодическое удаление опубликованных событий и истёкших квитанций.
-- Удаляются ограниченные пачки. Неподтверждённые события сохраняются.
CREATE FUNCTION prune_catalog_metadata() RETURNS void LANGUAGE sql AS $$
    DELETE FROM command_receipts WHERE ctid IN (
        SELECT ctid FROM command_receipts WHERE created_at < clock_timestamp() - interval '48 hours'
        ORDER BY created_at LIMIT 2000
    );
    DELETE FROM outbox WHERE event_id IN (
        SELECT event_id FROM outbox WHERE published_at < clock_timestamp() - interval '24 hours'
        ORDER BY published_at LIMIT 2000
    );
$$;

-- #14 S3, S4. ready и две SHA-256 передаются после долговечной записи обоих вариантов.
-- failed — терминальная ошибка обработки. Запаздывающая доставка остаётся no-op.
CREATE FUNCTION finish_photo(photo_id text, job_id uuid, result_status text,
                             thumb_checksum bytea DEFAULT NULL, card_checksum bytea DEFAULT NULL)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE photo photos%ROWTYPE;
DECLARE item listings%ROWTYPE;
BEGIN
    SELECT * INTO photo FROM photos WHERE id = photo_id AND accepted_event_id = job_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'accepted job not found' USING ERRCODE = 'P1001'; END IF;
    IF photo.status <> 'processing' THEN
        UPDATE photos SET accepted_at = photo.accepted_at WHERE id = photo_id;
        RETURN photo.status;
    END IF;
    IF photo.listing_id IS NOT NULL THEN
        SELECT * INTO item FROM listings WHERE id = photo.listing_id FOR UPDATE;
    END IF;
    UPDATE photos SET status = result_status, thumb_sha256 = thumb_checksum, card_sha256 = card_checksum
    WHERE id = photo_id;
    IF photo.id = ANY(item.photo_ids) THEN
        UPDATE listings SET version = version + 1 WHERE id = item.id RETURNING * INTO item;
        PERFORM enqueue_listing_change(item);
    END IF;
    RETURN result_status;
END;
$$;

-- #19 Восстановление поиска. Писатели заморожены. Непересекающиеся диапазоны
-- ID используют один PK, сравнение текстовых ID в базе с collation C.
-- Результат — индексируемые поля, ключ продолжения и монотонная версия.
CREATE FUNCTION scan_catalog_for_rebuild(range_start text, range_end text, after_id text)
RETURNS TABLE (listing_id text, version bigint, projection jsonb)
LANGUAGE sql STABLE AS $$
    SELECT item.id, item.version, search_projection(item) FROM listings AS item
    WHERE item.id >= range_start AND item.id < range_end AND (after_id IS NULL OR item.id > after_id)
    ORDER BY item.id LIMIT 500;
$$;
