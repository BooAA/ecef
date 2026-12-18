#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Generate doc/ecef-dev.texi from docs/*.md + docs/agents/*.md via pandoc."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path


def texinfo_escape(text: str) -> str:
    """Escape Texinfo special characters in plain text."""
    return text.replace("@", "@@").replace("{", "@{").replace("}", "@}")


def inlines_to_text(inlines: list) -> str:
    """Extract plain text from a pandoc inline list."""
    out: list[str] = []
    for node in inlines:
        t = node.get("t")
        c = node.get("c")
        if t == "Str":
            out.append(c)
        elif t in ("Space", "SoftBreak", "LineBreak"):
            out.append(" ")
        elif t == "Code":
            out.append(c[1])
        elif t in ("Emph", "Strong", "Strikeout", "Superscript", "Subscript", "SmallCaps"):
            out.append(inlines_to_text(c))
        elif t == "Quoted":
            out.append(inlines_to_text(c[1]))
        elif t in ("Link", "Span"):
            out.append(inlines_to_text(c[1] if t == "Link" else c[1]))
        elif t == "RawInline" and isinstance(c, list) and len(c) == 2:
            out.append(c[1])
    return "".join(out)


def parse_nodes_file(nodes_path: Path) -> list[dict]:
    """Parse doc/ecef-dev-nodes.txt into ordered node specifications."""
    entries: list[dict] = []
    for lineno, raw in enumerate(nodes_path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = [p.strip() for p in line.split("|")]
        if len(parts) != 4:
            raise ValueError(f"{nodes_path}:{lineno}: expected 4 pipe-separated fields, got: {raw!r}")
        rel_path, node_name, kind, title = parts
        if kind not in ("top", "chapter", "appendix"):
            raise ValueError(f"{nodes_path}:{lineno}: invalid kind {kind!r}")
        entries.append(
            {
                "rel_path": rel_path,
                "node": node_name,
                "kind": kind,
                "title": title,
            }
        )
    return entries


def sanitize_node_name(text: str) -> str:
    """Match pandoc's node name sanitization constraints (no commas, colons, periods)."""
    # Strip trailing/leading punctuation and replace characters Texinfo dislikes in @node
    s = re.sub(r"[,.:;()]+", " ", text)
    s = re.sub(r"\s+", " ", s).strip()
    return s


def transform_inlines(
    inlines: list,
    current_md: Path,
    docs_dir: Path,
    repo_root: Path,
    node_by_md: dict[Path, str],
) -> list:
    """Rewrite relative Markdown links into @ref cross-references or @file references."""
    out: list = []
    for node in inlines:
        t = node.get("t")
        c = node.get("c")
        if t == "Link":
            _attr, link_inlines, target = c
            url = target[0]
            if re.match(r"^(https?|mailto):", url):
                new_inlines = transform_inlines(
                    link_inlines, current_md, docs_dir, repo_root, node_by_md
                )
                out.append({"t": "Link", "c": [_attr, new_inlines, target]})
                continue

            url_path, _, _frag = url.partition("#")
            link_text = inlines_to_text(link_inlines).strip()

            if not url_path:
                # Same-file anchor: turn into plain code/text so no broken @uref remains
                out.append({"t": "Str", "c": link_text})
                continue

            resolved = (current_md.parent / url_path).resolve()
            if resolved in node_by_md:
                target_node = node_by_md[resolved]
                # Avoid commas/colons in @ref display text
                safe_text = texinfo_escape(re.sub(r"[,:]+", "", link_text))
                if (
                    not safe_text
                    or safe_text.endswith(".md")
                    or safe_text.lower() == target_node.lower()
                ):
                    ref = f"@ref{{{target_node}}}"
                else:
                    ref = f"@ref{{{target_node}, , {safe_text}}}"
                out.append({"t": "RawInline", "c": ["texinfo", ref]})
                continue

            readme_path = (repo_root / "README.md").resolve()
            if resolved == readme_path:
                out.append(
                    {
                        "t": "RawInline",
                        "c": ["texinfo", "@ref{Top, , ecef User Manual, ecef}"],
                    }
                )
                continue

            if not resolved.exists():
                raise ValueError(
                    f"{current_md}: broken relative link {url!r} (resolved to {resolved})"
                )

            try:
                repo_rel = resolved.relative_to(repo_root.resolve()).as_posix()
            except ValueError as exc:
                raise ValueError(f"{current_md}: link escapes repo root: {url!r}") from exc
            out.append(
                {"t": "RawInline", "c": ["texinfo", f"@file{{{texinfo_escape(repo_rel)}}}"]}
            )
            continue

        if t in ("Emph", "Strong", "Strikeout", "Superscript", "Subscript", "SmallCaps"):
            node = {"t": t, "c": transform_inlines(c, current_md, docs_dir, repo_root, node_by_md)}
        elif t == "Quoted":
            node = {"t": t, "c": [c[0], transform_inlines(c[1], current_md, docs_dir, repo_root, node_by_md)]}
        elif t == "Span":
            node = {"t": t, "c": [c[0], transform_inlines(c[1], current_md, docs_dir, repo_root, node_by_md)]}
        out.append(node)
    return out


def transform_blocks(
    blocks: list,
    current_md: Path,
    docs_dir: Path,
    repo_root: Path,
    node_by_md: dict[Path, str],
    seen_nodes: set[str],
    drop_first_h1: bool,
    chapter_tag: str,
    intro_only: bool = False,
) -> list:
    """Transform pandoc AST blocks: drop H1, ensure unique nodes, index headings, rewrite links."""
    out: list = []
    dropped_h1 = False
    stop_now = False

    def rewrite_block(blk: dict) -> list[dict]:
        nonlocal dropped_h1, stop_now
        if stop_now:
            return []
        t = blk.get("t")
        c = blk.get("c")

        if t == "Header":
            level, attr, inlines = c
            new_inlines = transform_inlines(inlines, current_md, docs_dir, repo_root, node_by_md)
            if level == 1 and drop_first_h1 and not dropped_h1:
                dropped_h1 = True
                return []
            if intro_only and level >= 2:
                stop_now = True
                return []
            # Shift heading levels by -1 only if needed? No: pandoc turns level 2 -> @section,
            # level 3 -> @subsection, level 4 -> @subsubsection.
            plain = inlines_to_text(new_inlines).strip()
            candidate = sanitize_node_name(plain)
            if candidate in seen_nodes:
                # Disambiguate colliding section node names across chapters
                disambig = f"{plain} ({chapter_tag})"
                new_inlines = [{"t": "Str", "c": disambig}]
                candidate = sanitize_node_name(disambig)
            seen_nodes.add(candidate)
            cindex = {"t": "RawBlock", "c": ["texinfo", f"@cindex {texinfo_escape(plain)}"]}
            return [{"t": "Header", "c": [level, attr, new_inlines]}, cindex]

        if t in ("Para", "Plain"):
            if len(c) == 1 and isinstance(c[0], dict) and c[0].get("t") == "Image":
                _iattr, alt_inlines, target = c[0]["c"]
                img_url = target[0]
                if not re.match(r"^(https?|mailto):", img_url):
                    resolved_img = (current_md.parent / img_url).resolve()
                    try:
                        rel_docs = resolved_img.relative_to(docs_dir.resolve()).as_posix()
                    except ValueError:
                        rel_docs = None
                    if rel_docs:
                        stem = re.sub(r"\.(svg|png|webp|jpg|jpeg)$", "", rel_docs)
                        alt_text = texinfo_escape(
                            re.sub(r"[,]+", "", inlines_to_text(alt_inlines).strip())
                        )
                        return [
                            {
                                "t": "RawBlock",
                                "c": ["texinfo", f"@image{{{texinfo_escape(stem)},,,{alt_text}}}"],
                            }
                        ]
            return [{"t": t, "c": transform_inlines(c, current_md, docs_dir, repo_root, node_by_md)}]

        if t == "BlockQuote":
            new_sub = []
            for sub in c:
                new_sub.extend(rewrite_block(sub))
            return [{"t": "BlockQuote", "c": new_sub}]

        if t == "BulletList":
            new_items = []
            for item in c:
                new_item = []
                for sub in item:
                    new_item.extend(rewrite_block(sub))
                new_items.append(new_item)
            return [{"t": "BulletList", "c": new_items}]

        if t == "OrderedList":
            list_attr, items = c
            new_items = []
            for item in items:
                new_item = []
                for sub in item:
                    new_item.extend(rewrite_block(sub))
                new_items.append(new_item)
            return [{"t": "OrderedList", "c": [list_attr, new_items]}]

        if t == "DefinitionList":
            new_defs = []
            for term, defs in c:
                new_term = transform_inlines(term, current_md, docs_dir, repo_root, node_by_md)
                new_def_list = []
                for d_blocks in defs:
                    nd = []
                    for sub in d_blocks:
                        nd.extend(rewrite_block(sub))
                    new_def_list.append(nd)
                new_defs.append([new_term, new_def_list])
            return [{"t": "DefinitionList", "c": new_defs}]

        if t == "Div":
            attr, sub_blocks = c
            new_sub = []
            for sub in sub_blocks:
                new_sub.extend(rewrite_block(sub))
            return [{"t": "Div", "c": [attr, new_sub]}]

        if t == "Table":
            # Table: [attr, caption, colspecs, thead, tbodies, tfoot]
            t_attr, caption, colspecs, thead, tbodies, tfoot = c
            def rw_cell(cell):
                c_attr, align, rspan, cspan, c_blocks = cell
                nb = []
                for sub in c_blocks:
                    nb.extend(rewrite_block(sub))
                return [c_attr, align, rspan, cspan, nb]
            def rw_row(row):
                r_attr, cells = row
                return [r_attr, [rw_cell(cell) for cell in cells]]
            new_thead = [thead[0], [rw_row(r) for r in thead[1]]]
            new_tbodies = [
                [tb[0], tb[1], [rw_row(r) for r in tb[2]], [rw_row(r) for r in tb[3]]]
                for tb in tbodies
            ]
            new_tfoot = [tfoot[0], [rw_row(r) for r in tfoot[1]]]
            return [{"t": "Table", "c": [t_attr, caption, colspecs, new_thead, new_tbodies, new_tfoot]}]

        return [blk]

    for blk in blocks:
        out.extend(rewrite_block(blk))
    return out


def pandoc_md_to_texinfo_body(
    md_path: Path,
    docs_dir: Path,
    repo_root: Path,
    node_by_md: dict[Path, str],
    seen_nodes: set[str],
    chapter_tag: str,
    intro_only: bool = False,
) -> str:
    """Convert one Markdown file to a Texinfo chapter body via pandoc."""
    res_json = subprocess.run(
        ["pandoc", "-f", "gfm", "-t", "json", str(md_path)],
        check=True,
        capture_output=True,
        text=True,
        encoding="utf-8",
    )
    ast = json.loads(res_json.stdout)
    ast["blocks"] = transform_blocks(
        ast["blocks"],
        md_path,
        docs_dir,
        repo_root,
        node_by_md,
        seen_nodes,
        drop_first_h1=True,
        chapter_tag=chapter_tag,
        intro_only=intro_only,
    )
    res_texi = subprocess.run(
        ["pandoc", "-f", "json", "-t", "texinfo"],
        input=json.dumps(ast),
        check=True,
        capture_output=True,
        text=True,
        encoding="utf-8",
    )
    lines = res_texi.stdout.splitlines()
    # Strip pandoc's @node Top / @top Top header (if any) and trailing blank lines.
    if len(lines) >= 2 and lines[0].strip() == "@node Top" and lines[1].strip().startswith("@top "):
        lines = lines[2:]
    while lines and not lines[0].strip():
        lines.pop(0)
    while lines and not lines[-1].strip():
        lines.pop()
    return "\n".join(lines)


def build_dev_texi(repo_root: Path, nodes_file: Path, out_texi: Path) -> None:
    """Assemble doc/ecef-dev.texi from ordered docs/*.md + docs/agents/*.md."""
    docs_dir = repo_root / "docs"
    entries = parse_nodes_file(nodes_file)
    node_by_md: dict[Path, str] = {}
    for e in entries:
        p = (docs_dir / e["rel_path"]).resolve()
        if not p.is_file():
            raise FileNotFoundError(f"Listed doc does not exist: {p}")
        node_by_md[p] = e["node"]

    seen_nodes: set[str] = {"Top", "Concept Index"}
    for e in entries:
        seen_nodes.add(e["node"])

    top_entry = next((e for e in entries if e["kind"] == "top"), None)
    chapter_entries = [e for e in entries if e["kind"] == "chapter"]
    appendix_entries = [e for e in entries if e["kind"] == "appendix"]

    top_body = ""
    if top_entry:
        top_md = (docs_dir / top_entry["rel_path"]).resolve()
        top_body = pandoc_md_to_texinfo_body(
            top_md, docs_dir, repo_root, node_by_md, seen_nodes, "Top", intro_only=True
        )

    parts: list[str] = [
        "\\input texinfo   @c -*-texinfo-*-",
        "@c %**start of header",
        "@setfilename ecef-dev.info",
        "@include version.texi",
        "@settitle ecef Developer Manual",
        "@documentencoding UTF-8",
        "@documentlanguage en",
        "@c %**end of header",
        "",
        "@copying",
        "This manual documents the internal architecture, build system, testing,",
        "and maintenance procedures of @code{ecef}, version @value{VERSION}.",
        "",
        "Copyright @copyright{} 2026 ecef contributors",
        "",
        "@quotation",
        "Permission is granted to copy, distribute and/or modify this document",
        "under the terms of the GNU General Public License as published by the",
        "Free Software Foundation; either version 3 of the License, or (at your",
        "option) any later version.",
        "@end quotation",
        "@end copying",
        "",
        "@dircategory Emacs misc features",
        "@direntry",
        "* ecef-dev: (ecef-dev).         ecef internals, architecture, and build guide.",
        "@end direntry",
        "",
        "@titlepage",
        "@title ecef Developer Manual",
        "@subtitle Internals, Architecture, and Build Guide (version @value{VERSION})",
        "@author ecef contributors",
        "@page",
        "@vskip 0pt plus 1filll",
        "@insertcopying",
        "@end titlepage",
        "",
        "@contents",
        "",
        "@ifnottex",
        "@node Top",
        "@top ecef Developer Manual",
        "",
        "This manual is generated from the Markdown developer documentation in",
        "@file{docs/} for @code{ecef} version @value{VERSION}.  For everyday",
        "installation and usage, see @ref{Top, , ecef User Manual, ecef}.",
        "",
        "@insertcopying",
    ]
    if top_body:
        parts.extend(["", top_body])

    parts.extend(["", "@menu"])
    for e in chapter_entries:
        parts.append(f"* {e['node']}::")
    if appendix_entries:
        parts.extend(["", "Appendices"])
        for e in appendix_entries:
            parts.append(f"* {e['node']}::")
    parts.extend(["", "Indices", "* Concept Index::", "@end menu", "@end ifnottex", ""])

    for e in chapter_entries + appendix_entries:
        md_path = (docs_dir / e["rel_path"]).resolve()
        cmd = "@chapter" if e["kind"] == "chapter" else "@appendix"
        body = pandoc_md_to_texinfo_body(
            md_path, docs_dir, repo_root, node_by_md, seen_nodes, e["node"]
        )
        parts.extend(
            [
                f"@node {e['node']}",
                f"{cmd} {e['title']}",
                f"@cindex {texinfo_escape(sanitize_node_name(e['node']))}",
                "",
                body,
                "",
            ]
        )

    parts.extend(
        [
            "@node Concept Index",
            "@unnumbered Concept Index",
            "",
            "@printindex cp",
            "",
            "@bye",
            "",
        ]
    )

    out_texi.parent.mkdir(parents=True, exist_ok=True)
    out_texi.write_text("\n".join(parts), encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
    )
    parser.add_argument(
        "--nodes",
        type=Path,
        default=None,
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=None,
    )
    args = parser.parse_args()
    repo_root = args.repo_root.resolve()
    nodes_file = (args.nodes or (repo_root / "doc" / "ecef-dev-nodes.txt")).resolve()
    out_texi = (args.output or (repo_root / "doc" / "ecef-dev.texi")).resolve()
    build_dev_texi(repo_root, nodes_file, out_texi)
    return 0


if __name__ == "__main__":
    sys.exit(main())
