#!/usr/bin/env python3
"""Checks recorded Codex app-server exchanges against the schema an installed Codex generates.

  codex-schema-check.py SCHEMA_DIR FIXTURE...

SCHEMA_DIR is the output of `codex app-server generate-json-schema --out`. Every message in a
fixture must name a method this Codex knows, in the right direction, and validate against its
schema. A response is checked against the request's `...Response` type. Prints `ok`, or one line
per problem and exits 1.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

TYPES = {
    "object": dict,
    "array": list,
    "string": str,
    "boolean": bool,
    "null": type(None),
}


def is_type(value, name: str) -> bool:
    if name == "integer":
        return isinstance(value, int) and not isinstance(value, bool)
    if name == "number":
        return isinstance(value, (int, float)) and not isinstance(value, bool)
    return isinstance(value, TYPES[name])


def errors(value, schema, defs: dict, path: str = "$") -> list[str]:
    """Returns why `value` breaks `schema`, covering the keywords Codex's schema uses."""
    if schema is True or schema == {}:
        return []
    if schema is False:
        return [f"{path}: nothing is allowed here"]
    if "$ref" in schema:
        return errors(value, defs[schema["$ref"].split("/")[-1]], defs, path)
    found: list[str] = []
    for part in schema.get("allOf", ()):
        found += errors(value, part, defs, path)
    for key in ("anyOf", "oneOf"):
        if key in schema and all(errors(value, opt, defs, path) for opt in schema[key]):
            titles = [opt.get("title") or opt.get("$ref") or opt.get("enum") for opt in schema[key]]
            found.append(f"{path}: matches none of {titles[:6]}")
    if "enum" in schema and value not in schema["enum"]:
        found.append(f"{path}: {value!r} is not one of {schema['enum']}")
    if "const" in schema and value != schema["const"]:
        found.append(f"{path}: {value!r} is not {schema['const']!r}")
    kinds = schema.get("type")
    if kinds is not None:
        kinds = kinds if isinstance(kinds, list) else [kinds]
        if not any(is_type(value, kind) for kind in kinds):
            return found + [f"{path}: {type(value).__name__} where {kinds} is expected"]
    if isinstance(value, dict):
        props = schema.get("properties", {})
        for key in schema.get("required", ()):
            if key not in value:
                found.append(f"{path}: missing {key}")
        extra = schema.get("additionalProperties", True)
        for key, item in value.items():
            if key in props:
                found += errors(item, props[key], defs, f"{path}.{key}")
            elif extra is False:
                found.append(f"{path}: {key} is not in this Codex's schema")
            elif isinstance(extra, dict):
                found += errors(item, extra, defs, f"{path}.{key}")
    if isinstance(value, list) and isinstance(schema.get("items"), dict):
        for at, item in enumerate(value):
            found += errors(item, schema["items"], defs, f"{path}[{at}]")
    return found


def variants(path: Path) -> tuple[dict, dict]:
    """Returns each method's message schema in one of the union files, and its definitions."""
    doc = json.loads(path.read_text())
    by_method = {}
    for option in doc["oneOf"]:
        for method in option["properties"]["method"]["enum"]:
            by_method[method] = option
    return by_method, doc.get("definitions", {})


def response_schema(root: Path, params_ref: str | None) -> dict | None:
    if not params_ref:
        return None
    name = params_ref.split("/")[-1].removesuffix("Params") + "Response"
    for where in (root, root / "v2", root / "v1"):
        if (where / f"{name}.json").is_file():
            return json.loads((where / f"{name}.json").read_text())
    return None


def main(argv: list[str]) -> int:
    root = Path(argv[1])
    client, client_defs = variants(root / "ClientRequest.json")
    server, server_defs = variants(root / "ServerRequest.json")
    notes, notes_defs = variants(root / "ServerNotification.json")
    client_notes, client_notes_defs = variants(root / "ClientNotification.json")
    rpc_error = json.loads((root / "JSONRPCError.json").read_text())
    problems: list[str] = []
    for fixture in argv[2:]:
        asked: dict[tuple[str, object], tuple[str, str | None]] = {}
        for number, line in enumerate(Path(fixture).read_text().splitlines(), 1):
            entry = json.loads(line)
            where = f"{Path(fixture).name}:{number}"
            msg, out = entry["msg"], entry["dir"] == "out"
            method = msg.get("method")
            if method is not None:
                table, defs = (
                    (client, client_defs)
                    if out and "id" in msg
                    else (client_notes, client_notes_defs)
                    if out
                    else (server, server_defs)
                    if "id" in msg
                    else (notes, notes_defs)
                )
                schema = table.get(method)
                if schema is None:
                    problems.append(f"{where}: {method} is not a method this Codex knows here")
                    continue
                problems += [f"{where} {method}: {e}" for e in errors(msg, schema, defs)]
                if "id" in msg:
                    params = schema["properties"].get("params", {})
                    # A request whose params may be left out names them in an `anyOf` with null.
                    refs = [params, *params.get("anyOf", ())]
                    ref = next((r["$ref"] for r in refs if "$ref" in r), None)
                    asked[(entry["dir"], msg["id"])] = (method, ref)
                continue
            # A response answers a request sent the other way.
            method, ref = asked.get(("in" if out else "out", msg.get("id")), (None, None))
            if method is None:
                problems.append(f"{where}: a response to no request")
                continue
            if "error" in msg:
                found = errors(msg, rpc_error, rpc_error.get("definitions", {}))
                problems += [f"{where} {method} error: {e}" for e in found]
                continue
            schema = response_schema(root, ref)
            if schema is None:
                problems.append(f"{where}: no response type for {method}")
                continue
            found = errors(msg.get("result"), schema, schema.get("definitions", {}))
            problems += [f"{where} {method} result: {e}" for e in found]
    for problem in problems:
        print(problem)
    if not problems:
        print("ok")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
