"""Use the CRDs installed by Helm and Argo CD as local kubeconform schemas."""
import json
import sys
from pathlib import Path

import yaml


def strict(schema):
    # Kubernetes normally prunes unknown fields. Fail on them here, but keep
    # free-form objects, maps (labels, annotations, ...) and preserved JSON.
    if not isinstance(schema, dict) or schema.get("x-kubernetes-preserve-unknown-fields"):
        return
    if "properties" in schema:
        schema.setdefault("additionalProperties", False)
        for field in schema["properties"].values():
            strict(field)
    strict(schema.get("items"))
    strict(schema.get("additionalProperties"))


def write_crd(spec, directory):
    kind = spec["names"]["kind"].lower()
    for version in spec["versions"]:
        if version["served"] and "schema" in version:
            schema = version["schema"]["openAPIV3Schema"]
            # Istio omits the standard Kubernetes envelope from its CRDs.
            fields = schema["properties"]
            fields["apiVersion"] = {"const": f'{spec["group"]}/{version["name"]}'}
            fields["kind"] = {"const": spec["names"]["kind"]}
            fields.setdefault("metadata", {"type": "object"})
            strict(schema)
            (directory / f'{kind}_{version["name"]}.json').write_text(json.dumps(schema))


if __name__ == "__main__":
    root = Path(sys.argv[1])
    for name in ["application", "appproject"]:
        write_crd(yaml.safe_load((root / f"{name}.yaml").read_text())["spec"], root)

    # The CRD type itself is recursive. Keep its references in the upstream
    # OpenAPI document instead of expanding them into a standalone schema.
    components = json.loads((root / "apiextensions.json").read_text())["components"]
    for definition in components["schemas"].values():
        strict(definition)
    resource = "io.k8s.apiextensions-apiserver.pkg.apis.apiextensions.v1.CustomResourceDefinition"
    schema = {"components": components, "$ref": "#/components/schemas/" + resource}
    (root / "customresourcedefinition_v1.json").write_text(json.dumps(schema))
