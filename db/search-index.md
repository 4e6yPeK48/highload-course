# search-index

OpenSearch, alias `listings-read` и `listings-write`. На документ приходится один `_id = listingId`. Идентификаторы и `thumbKey` хранятся как `keyword`, `title` и `description` — `text` с русским анализатором, `visible` — `boolean`, `categoryId` и `cityId` — `integer`, `priceKopecks` и `version` — `long`, `createdAt` — `date`. Контакт, причина решения и сведения о владельце остаются в каталоге. Проекция берётся целиком из сообщения ListingChanged.

| Связь | Операция | Запрос | Результат |
|---|---|---|---|
| 5 | `searchPage` | `POST /listings-read/_search?preference=_primary&allow_partial_search_results=false` | Полная страница с primary-шардов или ошибка. Дедлайн API и `timeout` поискового запроса действуют вместе. `timed_out=true` и частичные результаты преобразуются в ошибку. |
| 12a | `indexProjection` | `PUT /listings-write/_doc/{listingId}?version={version}&version_type=external&refresh=wait_for&wait_for_active_shards=1&require_alias=true` | HTTP 200/201 с `_shards`, `_version`, либо 409 более новой или равной версии. Тело `listingId`, `version` и поля `projection`. |
| 12b | `confirmProjection` | `POST /listings-read/_search?preference=_primary&routing={listingId}&allow_partial_search_results=false`, тело с `ids` по одному `listingId` и `_source: [version,visible]` | Последняя доступная поиску версия с текущего primary, включая скрытый документ. Смещение подтверждается при версии не ниже ожидаемой. |
| 12c | `rebuildIndexBulk` | `POST /_bulk` в новый конкретный индекс, до 500 пар NDJSON с `index` и `version_type=external_gte` | Поэлементный результат. Повтор использует неизменяемый снимок каталога. После заливки выполняются запуск реплик, `_refresh` и переключение alias, учтённые в окне DR. |

## Запрос поиска

- `bool.filter` включает `term visible=true`, опциональные `term` категории и города, `range` цены с `gte/lte`. `multi_match` по `title^2` и `description` добавляется в `must`, если задан текст.
- `sort` задаёт `createdAt desc, listingId desc` или `priceKopecks asc/desc, listingId asc`. Условия запроса и обе компоненты последнего ключа входят в подписанный курсор. Следующая страница передаёт `search_after` из курсора. Для страницы формируется 21 кандидат, ответ ограничен 20.
- `_source` поиска содержит `listingId,title,priceKopecks,cityId,thumbKey`. Поиск работает по текущему индексу. При изменении цены или состава выдачи между страницами клиент дедуплицирует результаты по `listingId` и может обновить выдачу с первой страницы.

Поиск и проверка видимости используют одну и ту же группу обслуживающих копий — текущие primary. Успех `wait_for` с `_shards.successful ≥ 1` и `_shards.failed = 0` подтверждает видимость на primary, даже если его реплика недоступна. При 409, неясном результате или частичном отказе `confirmProjection` проверяет видимую версию на текущем primary. При таймауте, частичном ответе, отсутствии документа или меньшей версии потребитель сохраняет прежнее смещение.

Явное `index.refresh_interval=1s`, по одной реплике на шард. После восстановления реплика снова служит резервом. Она принимает пользовательские чтения при продвижении OpenSearch в активный primary из синхронизированных копий. При потере primary запросы к нему возвращаются к обычному обслуживанию после назначения `STARTED`-лидера. Потребитель при повторе проверяет именно этого лидера. Восстановление всех реплик происходит параллельно с обработкой событий. [Маршрутизация поиска](https://docs.opensearch.org/latest/search-plugins/searching-data/search-shard-routing/) · [Подтверждения и refresh записи](https://docs.opensearch.org/latest/api-reference/document-apis/index-document/)

Скрытие записывается документом `visible=false` с версией. Такие документы остаются в индексе на всё время, пока возможен повтор исходных событий. Во время DR используется новый пустой индекс и замороженный каталог.
