"""Manifest v3: the single source of truth for one immutable snapshot generation.

A manifest is uploaded *after* every object it references.  Readers therefore
never see a manifest for a partially uploaded generation: a torn upload leaves
only unreferenced objects, which are ignored and later pruned.

All object names are generation-scoped, so two writers can never overwrite each
other's bytes.  This removes the old "new page + old meta.json" failure mode
that could restore a half environment.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Any

from .util import SnapshotError, safe_name

SCHEMA = 3
GENERATION_RE = re.compile(r"^[0-9]{8}T[0-9]{6}Z-r[0-9]+-a[0-9]+-[0-9a-f]{6}$")
SHA_RE = re.compile(r"^[0-9a-f]{64}$")


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise SnapshotError(f"invalid manifest: {message}")


def _validate_part(part: dict[str, Any]) -> None:
    _require(isinstance(part, dict), "part must be an object")
    name = part.get("name")
    _require(isinstance(name, str) and safe_name(name), f"unsafe part name {name!r}")
    size = part.get("bytes")
    _require(isinstance(size, int) and size >= 0, f"bad byte count for {name}")
    digest = part.get("sha256")
    _require(isinstance(digest, str) and bool(SHA_RE.fullmatch(digest)), f"bad sha256 for {name}")


FORMATS = (
    "tar",
    "tar.gz",
    "tar.zst",
    "tar.xz",
    "tar.bz2",
    "zstd",
    "gzip",
    "xz",
    "bzip2",
    "raw",
)


def validate_section(section: dict[str, Any], label: str) -> None:
    _require(isinstance(section, dict), f"{label} must be an object")
    state = section.get("state")
    _require(state in ("packed", "carried", "branch"), f"{label}.state={state!r}")
    if state == "branch":
        # A branch section carries no objects: the env-sync git ref is the
        # source.  It only records provenance, so there is nothing to validate
        # beyond the state itself.
        return
    parts = section.get("parts")
    _require(isinstance(parts, list) and parts, f"{label}.parts must be a non-empty list")
    for part in parts:
        _validate_part(part)
    total = section.get("bytes")
    _require(isinstance(total, int) and total >= 0, f"{label}.bytes")
    _require(total == sum(int(p["bytes"]) for p in parts), f"{label}.bytes does not equal its parts")
    fmt = section.get("format")
    _require(isinstance(fmt, str) and fmt in FORMATS, f"{label}.format")
    if section.get("state") == "carried":
        _require(isinstance(section.get("carried_from"), str), f"{label}.carried_from")
    if "db_bytes" in section:
        _require(isinstance(section["db_bytes"], int) and section["db_bytes"] >= 0, f"{label}.db_bytes")
    if "db_sha256" in section:
        _require(isinstance(section["db_sha256"], str) and bool(SHA_RE.fullmatch(section["db_sha256"])), f"{label}.db_sha256")


def _validate_part_scope(label: str, section: Section, generation: str) -> None:
    """Every object in a section must belong to exactly that section/generation.

    Immutable generation-scoped names are the core of the atomic-commit design.
    Verifying the embedded generation here means a manifest cannot mix pages
    from two generations, reference another section's objects, or point at a
    name the publisher never created.
    """
    if section.state == "branch":
        _require(not section.parts, f"{label} is branch-sourced but has objects")
        return
    source = section.carried_from or generation
    _require(
        bool(GENERATION_RE.fullmatch(source)),
        f"{label}.carried_from has an invalid generation {source!r}",
    )
    suffix = ""
    for index, part in enumerate(section.parts):
        prefix = f"g{source}.{label}."
        _require(part.name.startswith(prefix), f"{label} part {part.name!r} is outside {prefix}*")
        rest = part.name[len(prefix):]
        match = re.fullmatch(r"([0-9]{3})\.([A-Za-z0-9]+)", rest)
        _require(bool(match), f"{label} part {part.name!r} has an invalid object name")
        assert match is not None
        _require(int(match.group(1)) == index, f"{label} part {part.name!r} is out of order")
        if suffix:
            _require(match.group(2) == suffix, f"{label} parts use mixed formats")
        suffix = match.group(2)


@dataclass
class Part:
    name: str
    bytes: int
    sha256: str

    def to_dict(self) -> dict[str, Any]:
        return {"name": self.name, "bytes": self.bytes, "sha256": self.sha256}

    @classmethod
    def from_dict(cls, value: dict[str, Any]) -> "Part":
        return cls(name=value["name"], bytes=int(value["bytes"]), sha256=value["sha256"])


@dataclass
class Section:
    label: str
    state: str
    format: str
    parts: list[Part] = field(default_factory=list)
    packed_at: str = ""
    carried_from: str = ""
    extra: dict[str, Any] = field(default_factory=dict)

    @property
    def bytes(self) -> int:
        return sum(part.bytes for part in self.parts)

    @property
    def names(self) -> list[str]:
        return [part.name for part in self.parts]

    def to_dict(self) -> dict[str, Any]:
        out: dict[str, Any] = {
            "state": self.state,
            "format": self.format,
            "bytes": self.bytes,
            "parts": [part.to_dict() for part in self.parts],
        }
        if self.packed_at:
            out["packed_at"] = self.packed_at
        if self.carried_from:
            out["carried_from"] = self.carried_from
        out.update(self.extra)
        return out

    @classmethod
    def from_dict(cls, label: str, value: dict[str, Any]) -> "Section":
        validate_section(value, label)
        extra = {
            k: v
            for k, v in value.items()
            if k
            not in (
                "state",
                "format",
                "bytes",
                "parts",
                "packed_at",
                "carried_from",
            )
        }
        return cls(
            label=label,
            state=value["state"],
            # A branch section has no package format; keep it empty rather
            # than raising KeyError (it is never extracted).
            format=value.get("format", ""),
            parts=[Part.from_dict(p) for p in value.get("parts") or []],
            packed_at=value.get("packed_at", ""),
            carried_from=value.get("carried_from", ""),
            extra=extra,
        )

    def carried(self, source_generation: str) -> "Section":
        # Keep the original packing generation when carrying an already-carried
        # section.  Object names are generation-scoped forever, so rewriting
        # carried_from to the immediately previous generation would make the
        # manifest reference names that do not exist under that generation.
        origin = self.carried_from or source_generation
        return Section(
            label=self.label,
            state="carried",
            format=self.format,
            parts=list(self.parts),
            packed_at=self.packed_at,
            carried_from=origin,
            extra=dict(self.extra),
        )


@dataclass
class Manifest:
    generation: str
    created_at: str
    env: Section | None = None
    env_db: Section | None = None
    targets: Section | None = None
    records: Section | None = None
    run: dict[str, Any] = field(default_factory=dict)
    sources: dict[str, Any] = field(default_factory=dict)
    notes: dict[str, Any] = field(default_factory=dict)
    schema: int = SCHEMA

    @property
    def all_sections(self) -> list[Section]:
        return [s for s in (self.env, self.env_db, self.targets, self.records) if s]

    def all_parts(self) -> list[Part]:
        out: list[Part] = []
        for section in self.all_sections:
            out.extend(section.parts)
        return out

    def asset_names(self) -> set[str]:
        return {p.name for p in self.all_parts()}

    def env_packed_at(self) -> str:
        if self.env and self.env.packed_at:
            return self.env.packed_at
        return self.created_at

    def to_dict(self) -> dict[str, Any]:
        out: dict[str, Any] = {
            "schema": self.schema,
            "generation": self.generation,
            "created_at": self.created_at,
            "run": self.run,
            "sources": self.sources,
            "notes": self.notes,
        }
        if self.env:
            out["env"] = self.env.to_dict()
        if self.env_db:
            out["env_db"] = self.env_db.to_dict()
        if self.targets:
            out["targets"] = self.targets.to_dict()
        if self.records:
            out["records"] = self.records.to_dict()
        return out

    @classmethod
    def from_dict(cls, value: dict[str, Any]) -> "Manifest":
        _require(isinstance(value, dict), "root must be an object")
        _require(value.get("schema") == SCHEMA, f"schema must be {SCHEMA}")
        gen = value.get("generation")
        _require(isinstance(gen, str) and bool(GENERATION_RE.fullmatch(gen)), f"bad generation {gen!r}")
        created = value.get("created_at")
        _require(isinstance(created, str) and "T" in created, "bad created_at")
        for key in ("run", "sources", "notes"):
            raw = value.get(key)
            _require(raw is None or isinstance(raw, dict), f"{key} must be an object")
        manifest = cls(
            generation=gen,
            created_at=created,
            env=Section.from_dict("env", value["env"]) if value.get("env") else None,
            env_db=Section.from_dict("env_db", value["env_db"]) if value.get("env_db") else None,
            targets=Section.from_dict("targets", value["targets"]) if value.get("targets") else None,
            records=Section.from_dict("records", value["records"]) if value.get("records") else None,
            run=value.get("run") or {},
            sources=value.get("sources") or {},
            notes=value.get("notes") or {},
        )
        if manifest.env and manifest.env.state != "branch":
            _require(manifest.env_db is not None, "env is packed but env_db is missing")
        if manifest.env_db and not manifest.env:
            _require(False, "env_db exists without env")
        for label in ("env", "env_db", "targets", "records"):
            section = getattr(manifest, label)
            if section is not None:
                _validate_part_scope(label, section, manifest.generation)
        return manifest

    def have_complete_env(self) -> bool:
        return bool(
            self.env
            and self.env.state == "packed"
            and self.env_db
            and self.env_db.state == "packed"
        )


def manifest_asset_name(generation: str) -> str:
    return f"snapshot.{generation}.json"


def object_name(generation: str, section: str, index: int, suffix: str) -> str:
    if not safe_name(generation):
        raise SnapshotError(f"unsafe generation {generation!r}")
    if not re.fullmatch(r"[a-z0-9_]+", section):
        raise SnapshotError(f"unsafe section {section!r}")
    return f"g{generation}.{section}.{index:03d}.{suffix}"
