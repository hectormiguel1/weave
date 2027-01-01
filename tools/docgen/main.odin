package main

import docfmt "core:odin/doc-format"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

DEFAULT_REPO_URL :: "https://github.com/hectormiguel1/weave/blob/main"
DEFAULT_OUT_DIR  :: "docs/reference"
MAX_TYPE_DEPTH   :: 16

Package_Spec :: struct {
	dir:      string,
	name:     string,
	out_file: string,
	summary:  string,
}

PUBLIC_PACKAGES := []Package_Spec{
	{".", "weave", "weave.md", "Root cooperative task runtime, scheduler, scopes, channels, streams, files, and networking."},
	{"tasks", "tasks", "tasks.md", "Re-exported task, future, promise, scope, and group APIs from the root package (`odin doc -doc-format` omits single-proc aliases; see `weave.md` for full signatures)."},
	{"streams", "streams", "streams.md", "Re-exported channel, select, stream, sink, source, and dispatcher APIs (`odin doc -doc-format` omits single-proc aliases; see `weave.md` for full signatures)."},
	{"files", "files", "files.md", "Re-exported async file I/O, filesystem provider, and batch loading APIs (`odin doc -doc-format` omits single-proc aliases; see `weave.md` for full signatures)."},
	{"net", "net", "net.md", "Re-exported TCP, UDP, DNS, and async socket transfer APIs (`odin doc -doc-format` omits single-proc aliases; see `weave.md` for full signatures)."},
	{"memory", "memory", "memory.md", "Reference-counted byte leases and reusable buffer pools (no runtime required)."},
	{"fsmodel", "fsmodel", "fsmodel.md", "Filesystem entry metadata, open flags, and mutation request models."},
	{"containerfs", "containerfs", "containerfs.md", "Hierarchical container filesystem with catalog, compression, and mutation support."},
	{"archivefs", "archivefs", "archivefs.md", "Read-only archive filesystem provider with nested mounting."},
}

Options :: struct {
	out_dir:  string,
	repo_url: string,
	odin_bin: string,
	check:    bool,
}

Doc_Error :: enum {
	None,
	Header_Too_Small,
	Invalid_Magic,
	Invalid_Version,
	Data_Too_Small,
	Invalid_Header_Size,
	Table_Out_Of_Bounds,
}

Entity_Group :: struct {
	constants:   [dynamic]^docfmt.Entity,
	types:       [dynamic]^docfmt.Entity,
	procs:       [dynamic]^docfmt.Entity,
	proc_groups: [dynamic]^docfmt.Entity,
	vars:        [dynamic]^docfmt.Entity,
}

Package_Stats :: struct {
	spec:        Package_Spec,
	constants:   int,
	types:       int,
	procs:       int,
	proc_groups: int,
	vars:        int,
}

main :: proc() {
	opts, ok := parse_args(os.args[1:])
	if !ok {
		print_usage()
		os.exit(2)
	}
	if !run_docgen(opts) {
		os.exit(1)
	}
}

print_usage :: proc() {
	fmt.eprintln("usage: docgen [--out <dir>] [--check] [--odin <path>] [--repo-url <url>]")
}

parse_args :: proc(args: []string) -> (opts: Options, ok: bool) {
	opts.out_dir = DEFAULT_OUT_DIR
	opts.repo_url = DEFAULT_REPO_URL

	i := 0
	for i < len(args) {
		arg := args[i]
		switch arg {
		case "--check":
			opts.check = true
			i += 1
		case "--out":
			if i + 1 >= len(args) { return {}, false }
			opts.out_dir = args[i + 1]
			i += 2
		case "--odin":
			if i + 1 >= len(args) { return {}, false }
			opts.odin_bin = args[i + 1]
			i += 2
		case "--repo-url":
			if i + 1 >= len(args) { return {}, false }
			opts.repo_url = strings.trim_right(args[i + 1], "/")
			i += 2
		case "-h", "--help":
			return {}, false
		case:
			fmt.eprintfln("docgen: unknown argument %q", arg)
			return {}, false
		}
	}
	return opts, true
}

resolve_odin_bin :: proc(override: string) -> string {
	if override != "" {
		return override
	}
	if env := os.get_env("WEAVE_ODIN", context.temp_allocator); env != "" {
		return env
	}
	return "odin"
}

validate_header :: proc(data: []byte) -> (h: ^docfmt.Header, err: Doc_Error) {
	if len(data) < size_of(docfmt.Header_Base) {
		return nil, .Header_Too_Small
	}
	base := (^docfmt.Header_Base)(raw_data(data))
	if string(base.magic[:]) != docfmt.Magic_String {
		return nil, .Invalid_Magic
	}
	if base.version != docfmt.Version_Type_Default {
		return nil, .Invalid_Version
	}
	if int(base.total_size) > len(data) {
		return nil, .Data_Too_Small
	}
	if int(base.header_size) < size_of(docfmt.Header) || base.header_size > base.total_size {
		return nil, .Invalid_Header_Size
	}
	hdr := (^docfmt.Header)(base)
	total := u64(base.total_size)
	if !array_in_bounds(hdr.files, size_of(docfmt.File), total) ||
		!array_in_bounds(hdr.pkgs, size_of(docfmt.Pkg), total) ||
		!array_in_bounds(hdr.entities, size_of(docfmt.Entity), total) ||
		!array_in_bounds(hdr.types, size_of(docfmt.Type), total) {
		return nil, .Table_Out_Of_Bounds
	}
	return hdr, .None
}

array_in_bounds :: proc(arr: docfmt.Array($T), elem_size: int, total_size: u64) -> bool {
	end := u64(arr.offset) + u64(arr.length) * u64(elem_size)
	return end <= total_size
}

run_docgen :: proc(opts: Options) -> bool {
	odin_bin := resolve_odin_bin(opts.odin_bin)
	repo_root, root_err := os.get_working_directory(context.temp_allocator)
	if root_err != nil {
		fmt.eprintfln("docgen: failed to get working directory: %v", root_err)
		return false
	}
	repo_root_norm := normalize_path(repo_root)

	tmp_dir, tmp_err := os.make_directory_temp("", "weave-docgen-*", context.temp_allocator)
	if tmp_err != nil {
		fmt.eprintfln("docgen: failed to create temp dir: %v", tmp_err)
		return false
	}
	defer _ = os.remove_all(tmp_dir)

	target_dir := opts.out_dir
	if opts.check {
		joined, jerr := os.join_path({tmp_dir, "out"}, context.temp_allocator)
		if jerr != nil {
			fmt.eprintfln("docgen: join_path failed: %v", jerr)
			return false
		}
		target_dir = joined
	}
	if !os.exists(target_dir) {
		if mkerr := os.make_directory_all(target_dir); mkerr != nil && mkerr != .Exist {
			fmt.eprintfln("docgen: failed to create output dir %q: %v", target_dir, mkerr)
			return false
		}
	}

	stats := make([dynamic]Package_Stats, 0, len(PUBLIC_PACKAGES), context.temp_allocator)
	for spec in PUBLIC_PACKAGES {
		doc_base, jerr := os.join_path({tmp_dir, spec.name}, context.temp_allocator)
		if jerr != nil {
			fmt.eprintfln("docgen: join_path failed for %s: %v", spec.name, jerr)
			return false
		}
		doc_file := fmt.tprintf("%s.odin-doc", doc_base)
		out_flag := fmt.tprintf("-out:%s", doc_base)
		cmd := []string{odin_bin, "doc", spec.dir, "-doc-format", out_flag}
		state, _, stderr, exec_err := os.process_exec({command = cmd}, context.temp_allocator)
		if exec_err != nil {
			fmt.eprintfln("docgen: failed to run %s for %s: %v", odin_bin, spec.dir, exec_err)
			return false
		}
		if !state.exited || state.exit_code != 0 {
			fmt.eprintfln("docgen: odin doc failed for %s (exit %d):\n%s", spec.dir, state.exit_code, string(stderr))
			return false
		}

		data, rerr := os.read_entire_file(doc_file, context.temp_allocator)
		if rerr != nil {
			fmt.eprintfln("docgen: failed to read %s: %v", doc_file, rerr)
			return false
		}

		hdr, verr := validate_header(data)
		if verr != .None {
			fmt.eprintfln("docgen: invalid .odin-doc for %s: %v", spec.name, verr)
			return false
		}

		pkg_abs := repo_root_norm
		if spec.dir != "." {
			pkg_abs = fmt.tprintf("%s/%s", repo_root_norm, spec.dir)
		}
		pkg_md, pkg_stats, ok := render_package(hdr, spec, pkg_abs, repo_root_norm, opts.repo_url)
		if !ok {
			fmt.eprintfln("docgen: package %q not found in %s", spec.dir, doc_file)
			return false
		}
		append(&stats, pkg_stats)

		out_path, perr := os.join_path({target_dir, spec.out_file}, context.temp_allocator)
		if perr != nil {
			fmt.eprintfln("docgen: join_path failed for %s: %v", spec.out_file, perr)
			return false
		}
		if werr := os.write_entire_file(out_path, pkg_md); werr != nil {
			fmt.eprintfln("docgen: failed to write %s: %v", out_path, werr)
			return false
		}
	}

	index_md := render_index(stats[:], opts.repo_url)
	index_path, ierr := os.join_path({target_dir, "index.md"}, context.temp_allocator)
	if ierr != nil {
		fmt.eprintfln("docgen: join_path failed for index.md: %v", ierr)
		return false
	}
	if werr := os.write_entire_file(index_path, index_md); werr != nil {
		fmt.eprintfln("docgen: failed to write %s: %v", index_path, werr)
		return false
	}

	if opts.check {
		return check_dirs_equal(opts.out_dir, target_dir)
	}
	return true
}

check_dirs_equal :: proc(existing_dir, generated_dir: string) -> bool {
	ok := true
	expected_names := make([dynamic]string, 0, len(PUBLIC_PACKAGES) + 1, context.temp_allocator)
	append(&expected_names, "index.md")
	for spec in PUBLIC_PACKAGES {
		append(&expected_names, spec.out_file)
	}
	slice.sort(expected_names[:])

	for name in expected_names {
		gen_path, gerr := os.join_path({generated_dir, name}, context.temp_allocator)
		cur_path, cerr := os.join_path({existing_dir, name}, context.temp_allocator)
		if gerr != nil || cerr != nil {
			fmt.eprintfln("docgen: path error checking %s", name)
			return false
		}
		if !os.exists(cur_path) {
			fmt.eprintfln("docgen --check: missing %s", cur_path)
			ok = false
			continue
		}
		gen_bytes, rge := os.read_entire_file(gen_path, context.temp_allocator)
		cur_bytes, rce := os.read_entire_file(cur_path, context.temp_allocator)
		if rge != nil || rce != nil {
			fmt.eprintfln("docgen --check: failed to read %s", name)
			ok = false
			continue
		}
		if string(gen_bytes) != string(cur_bytes) {
			fmt.eprintfln("docgen --check: out of date %s", cur_path)
			ok = false
		}
	}

	if os.exists(existing_dir) {
		entries, derr := os.read_all_directory_by_path(existing_dir, context.temp_allocator)
		if derr == nil {
			for entry in entries {
				if entry.type == .Directory { continue }
				found := false
				for name in expected_names {
					if entry.name == name {
						found = true
						break
					}
				}
				if !found {
					fmt.eprintfln("docgen --check: unexpected file %s/%s", existing_dir, entry.name)
					ok = false
				}
			}
		}
	}
	return ok
}

normalize_path :: proc(p: string) -> string {
	s, _ := strings.replace_all(p, "\\", "/", context.temp_allocator)
	return strings.trim_right(s, "/")
}

repo_relpath :: proc(abs_file, repo_root_norm: string) -> (rel: string, ok: bool) {
	norm := normalize_path(abs_file)
	if norm == repo_root_norm {
		return ".", true
	}
	prefix := fmt.tprintf("%s/", repo_root_norm)
	if strings.has_prefix(norm, prefix) {
		return norm[len(prefix):], true
	}
	return "", false
}

find_target_pkg :: proc(hdr: ^docfmt.Header, pkg_abs_norm: string) -> ^docfmt.Pkg {
	base := &hdr.base
	pkgs := docfmt.from_array(base, hdr.pkgs)
	for i := 1; i < len(pkgs); i += 1 {
		fp := normalize_path(docfmt.from_string(base, pkgs[i].fullpath))
		if fp == pkg_abs_norm {
			return &pkgs[i]
		}
	}
	// Fallback: match the first non-builtin init package if path casing differed.
	for i := 1; i < len(pkgs); i += 1 {
		if .Init in pkgs[i].flags && .Builtin not_in pkgs[i].flags && .Runtime not_in pkgs[i].flags {
			return &pkgs[i]
		}
	}
	return nil
}

group_pkg_entities :: proc(hdr: ^docfmt.Header, pkg: ^docfmt.Pkg) -> Entity_Group {
	base := &hdr.base
	entities := docfmt.from_array(base, hdr.entities)
	entries := docfmt.from_array(base, pkg.entries)

	g: Entity_Group
	g.constants   = make([dynamic]^docfmt.Entity, 0, 16, context.temp_allocator)
	g.types       = make([dynamic]^docfmt.Entity, 0, 16, context.temp_allocator)
	g.procs       = make([dynamic]^docfmt.Entity, 0, 32, context.temp_allocator)
	g.proc_groups = make([dynamic]^docfmt.Entity, 0, 8, context.temp_allocator)
	g.vars        = make([dynamic]^docfmt.Entity, 0, 8, context.temp_allocator)

	for entry in entries {
		idx := int(entry.entity)
		if idx <= 0 || idx >= len(entities) { continue }
		ent := &entities[idx]
		if .Private in ent.flags { continue }
		if is_test_entity(hdr, ent) { continue }
		name := docfmt.from_string(base, ent.name)
		if name == "" || strings.has_prefix(name, "_") { continue }
		#partial switch ent.kind {
		case .Constant:
			append(&g.constants, ent)
		case .Type_Name:
			append(&g.types, ent)
		case .Procedure:
			append(&g.procs, ent)
		case .Proc_Group:
			append(&g.proc_groups, ent)
		case .Variable:
			append(&g.vars, ent)
		}
	}

	sort_entities(base, g.constants[:])
	sort_entities(base, g.types[:])
	sort_entities(base, g.procs[:])
	sort_entities(base, g.proc_groups[:])
	sort_entities(base, g.vars[:])
	return g
}

is_test_entity :: proc(hdr: ^docfmt.Header, ent: ^docfmt.Entity) -> bool {
	base := &hdr.base
	files := docfmt.from_array(base, hdr.files)
	fidx := int(ent.pos.file)
	if fidx > 0 && fidx < len(files) {
		fname := normalize_path(docfmt.from_string(base, files[fidx].name))
		if strings.has_suffix(fname, "_test.odin") {
			return true
		}
	}
	attrs := docfmt.from_array(base, ent.attributes)
	for attr in attrs {
		if docfmt.from_string(base, attr.name) == "test" {
			return true
		}
	}
	return false
}

sort_entities :: proc(base: ^docfmt.Header_Base, ents: []^docfmt.Entity) {
	if len(ents) <= 1 { return }
	for i := 1; i < len(ents); i += 1 {
		key := ents[i]
		key_name := docfmt.from_string(base, key.name)
		j := i - 1
		for j >= 0 && docfmt.from_string(base, ents[j].name) > key_name {
			ents[j + 1] = ents[j]
			j -= 1
		}
		ents[j + 1] = key
	}
}

sort_entity_names :: proc(names: []string) {
	slice.sort(names)
}

render_index :: proc(stats: []Package_Stats, repo_url: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintln(&b, "# API reference")
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "Generated by `tools/docgen` from `odin doc -doc-format`. Do not edit these files by hand.")
	fmt.sbprintln(&b)
	fmt.sbprintfln(&b, "Regenerate with `odin run tools/docgen -- --out docs/reference`. Verify freshness with `odin run tools/docgen -- --out docs/reference --check`. Source links target `%s`.", repo_url)
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, "| Package | Constants | Types | Procedures | Groups | Variables | Total | Description |")
	fmt.sbprintln(&b, "| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |")
	for st in stats {
		total := st.constants + st.types + st.procs + st.proc_groups + st.vars
		fmt.sbprintfln(
			&b,
			"| [`%s`](%s) | %d | %d | %d | %d | %d | %d | %s |",
			st.spec.name,
			st.spec.out_file,
			st.constants,
			st.types,
			st.procs,
			st.proc_groups,
			st.vars,
			total,
			escape_table_cell(st.spec.summary),
		)
	}
	return strings.to_string(b)
}

render_package :: proc(
	hdr: ^docfmt.Header,
	spec: Package_Spec,
	pkg_abs_norm: string,
	repo_root_norm: string,
	repo_url: string,
) -> (md: string, st: Package_Stats, ok: bool) {
	pkg := find_target_pkg(hdr, pkg_abs_norm)
	if pkg == nil {
		return "", {}, false
	}

	base := &hdr.base
	group := group_pkg_entities(hdr, pkg)
	st = Package_Stats{
		spec        = spec,
		constants   = len(group.constants),
		types       = len(group.types),
		procs       = len(group.procs),
		proc_groups = len(group.proc_groups),
		vars        = len(group.vars),
	}

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "# Package `%s`", spec.name)
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, escape_md_prose(spec.summary))
	fmt.sbprintln(&b)

	pkg_docs := strings.trim_space(docfmt.from_string(base, pkg.docs))
	if pkg_docs != "" {
		fmt.sbprintln(&b, format_doc_comment(pkg_docs))
		fmt.sbprintln(&b)
	}

	dir_label := spec.dir
	if dir_label == "." { dir_label = "repository root" }
	if spec.dir == "." {
		fmt.sbprintfln(&b, "Source: [%s](%s).", dir_label, strings.trim_suffix(repo_url, "/blob/main"))
	} else {
		fmt.sbprintfln(&b, "Source: [`%s/`](%s/%s).", spec.dir, repo_url, spec.dir)
	}
	fmt.sbprintln(&b)

	total := st.constants + st.types + st.procs + st.proc_groups + st.vars
	fmt.sbprintln(&b, "| Constants | Types | Procedures | Groups | Variables | Total |")
	fmt.sbprintln(&b, "| ---: | ---: | ---: | ---: | ---: | ---: |")
	fmt.sbprintfln(&b, "| %d | %d | %d | %d | %d | %d |", st.constants, st.types, st.procs, st.proc_groups, st.vars, total)
	fmt.sbprintln(&b)

	render_section(&b, hdr, "Constants", group.constants[:], repo_root_norm, repo_url)
	render_section(&b, hdr, "Types", group.types[:], repo_root_norm, repo_url)
	render_section(&b, hdr, "Procedures", group.procs[:], repo_root_norm, repo_url)
	render_section(&b, hdr, "Procedure groups", group.proc_groups[:], repo_root_norm, repo_url)
	render_section(&b, hdr, "Variables", group.vars[:], repo_root_norm, repo_url)

	return strings.to_string(b), st, true
}

render_section :: proc(
	b: ^strings.Builder,
	hdr: ^docfmt.Header,
	title: string,
	ents: []^docfmt.Entity,
	repo_root_norm: string,
	repo_url: string,
) {
	if len(ents) == 0 { return }
	base := &hdr.base
	fmt.sbprintfln(b, "## %s", title)
	fmt.sbprintln(b)

	for ent in ents {
		name := docfmt.from_string(base, ent.name)
		fmt.sbprintfln(b, "### `%s`", name)
		fmt.sbprintln(b)

		sig := render_entity_signature(hdr, ent)
		fmt.sbprintln(b, "```odin")
		fmt.sbprintln(b, sig)
		fmt.sbprintln(b, "```")
		fmt.sbprintln(b)

		doc_text := strings.trim_space(docfmt.from_string(base, ent.docs))
		if doc_text == "" {
			doc_text = strings.trim_space(docfmt.from_string(base, ent.comment))
		}
		if doc_text != "" {
			fmt.sbprintln(b, format_doc_comment(doc_text))
			fmt.sbprintln(b)
		}

		if link := format_source_link(hdr, ent.pos, repo_root_norm, repo_url); link != "" {
			fmt.sbprintfln(b, "Defined at %s.", link)
			fmt.sbprintln(b)
		}
	}
}

format_source_link :: proc(hdr: ^docfmt.Header, pos: docfmt.Position, repo_root_norm, repo_url: string) -> string {
	base := &hdr.base
	files := docfmt.from_array(base, hdr.files)
	fidx := int(pos.file)
	if fidx <= 0 || fidx >= len(files) {
		return ""
	}
	file_path := docfmt.from_string(base, files[fidx].name)
	rel, ok := repo_relpath(file_path, repo_root_norm)
	if !ok {
		return ""
	}
	line := int(pos.line)
	if line <= 0 {
		return fmt.tprintf("[`%s`](%s/%s)", rel, repo_url, rel)
	}
	return fmt.tprintf("[`%s:%d`](%s/%s#L%d)", rel, line, repo_url, rel, line)
}

render_entity_signature :: proc(hdr: ^docfmt.Header, ent: ^docfmt.Entity) -> string {
	base := &hdr.base
	name := docfmt.from_string(base, ent.name)
	init := strings.trim_space(docfmt.from_string(base, ent.init_string))
	entities := docfmt.from_array(base, hdr.entities)

	#partial switch ent.kind {
	case .Constant:
		type_str := render_type_idx(hdr, ent.type, 0, false)
		if type_str != "" && init != "" && !is_untyped_basic(hdr, ent.type) {
			return fmt.tprintf("%s: %s : %s", name, type_str, init)
		}
		if init != "" {
			return fmt.tprintf("%s :: %s", name, init)
		}
		if type_str != "" {
			return fmt.tprintf("%s: %s", name, type_str)
		}
		return fmt.tprintf("%s :: /* constant */", name)

	case .Variable:
		type_str := render_type_idx(hdr, ent.type, 0, false)
		if type_str != "" && init != "" {
			return fmt.tprintf("%s: %s = %s", name, type_str, init)
		}
		if type_str != "" {
			return fmt.tprintf("%s: %s", name, type_str)
		}
		if init != "" {
			return fmt.tprintf("%s := %s", name, init)
		}
		return name

	case .Type_Name:
		distinct_kw := ""
		if .Type_Alias not_in ent.flags && ent.type != 0 {
			types := docfmt.from_array(base, hdr.types)
			tidx := int(ent.type)
			if tidx > 0 && tidx < len(types) && types[tidx].kind == .Named {
				distinct_kw = "distinct "
			}
		}
		if init != "" && is_alias_expr(init) {
			return fmt.tprintf("%s :: %s", name, init)
		}
		type_str := render_type_idx(hdr, ent.type, 0, true)
		if type_str != "" && type_str != name {
			if distinct_kw != "" && !strings.has_prefix(type_str, "distinct ") {
				return fmt.tprintf("%s :: %s%s", name, distinct_kw, type_str)
			}
			return fmt.tprintf("%s :: %s", name, type_str)
		}
		if init != "" {
			return fmt.tprintf("%s :: %s", name, init)
		}
		return fmt.tprintf("%s :: /* type */", name)

	case .Procedure:
		type_str := render_type_idx(hdr, ent.type, 0, true)
		if type_str == "" && init != "" {
			return fmt.tprintf("%s :: %s", name, init)
		}
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprint(&b, name)
		fmt.sbprint(&b, " :: ")
		fmt.sbprint(&b, type_str)
		append_where_clauses(&b, base, ent.where_clauses)
		return strings.to_string(b)

	case .Proc_Group:
		grouped := docfmt.from_array(base, ent.grouped_entities)
		parts := make([dynamic]string, 0, len(grouped), context.temp_allocator)
		for gi in grouped {
			idx := int(gi)
			if idx > 0 && idx < len(entities) {
				append(&parts, docfmt.from_string(base, entities[idx].name))
			}
		}
		if len(parts) > 0 {
			return fmt.tprintf("%s :: proc{{%s}}", name, strings.join(parts[:], ", ", context.temp_allocator))
		}
		if init != "" {
			return fmt.tprintf("%s :: %s", name, init)
		}
		return fmt.tprintf("%s :: proc{{}}", name)
	}
	return name
}

is_alias_expr :: proc(init: string) -> bool {
	if init == "" { return false }
	if strings.contains_any(init, "\n\r{}") { return false }
	return strings.contains(init, ".")
}

is_untyped_basic :: proc(hdr: ^docfmt.Header, tidx: docfmt.Type_Index) -> bool {
	types := docfmt.from_array(&hdr.base, hdr.types)
	i := int(tidx)
	if i <= 0 || i >= len(types) { return false }
	t := &types[i]
	if t.kind != .Basic { return false }
	flags := transmute(docfmt.Type_Flags_Basic)t.flags
	return .Untyped in flags
}

render_type_idx :: proc(hdr: ^docfmt.Header, tidx: docfmt.Type_Index, depth: int, expand_named: bool) -> string {
	if depth > MAX_TYPE_DEPTH {
		return "..."
	}
	base := &hdr.base
	types := docfmt.from_array(base, hdr.types)
	idx := int(tidx)
	if idx <= 0 || idx >= len(types) {
		return ""
	}
	t := &types[idx]
	sub_types := docfmt.from_array(base, t.types)
	entities := docfmt.from_array(base, hdr.entities)
	t_ents := docfmt.from_array(base, t.entities)

	switch t.kind {
	case .Invalid:
		return ""
	case .Basic, .Generic:
		return docfmt.from_string(base, t.name)
	case .Named:
		name := docfmt.from_string(base, t.name)
		if !expand_named || len(sub_types) == 0 {
			return name
		}
		return render_type_idx(hdr, sub_types[0], depth + 1, false)
	case .Pointer:
		if len(sub_types) == 0 { return "rawptr" }
		return fmt.tprintf("^%s", render_type_idx(hdr, sub_types[0], depth + 1, false))
	case .Multi_Pointer:
		if len(sub_types) == 0 { return "[^]rawptr" }
		return fmt.tprintf("[^]%s", render_type_idx(hdr, sub_types[0], depth + 1, false))
	case .Soa_Pointer:
		if len(sub_types) == 0 { return "#soa^..." }
		return fmt.tprintf("#soa^%s", render_type_idx(hdr, sub_types[0], depth + 1, false))
	case .Slice:
		if len(sub_types) == 0 { return "[]..." }
		return fmt.tprintf("[]%s", render_type_idx(hdr, sub_types[0], depth + 1, false))
	case .Dynamic_Array:
		if len(sub_types) == 0 { return "[dynamic]..." }
		return fmt.tprintf("[dynamic]%s", render_type_idx(hdr, sub_types[0], depth + 1, false))
	case .Array:
		elem := ""
		if len(sub_types) > 0 { elem = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		if len(sub_types) > 1 && sub_types[1] != 0 {
			return fmt.tprintf("[%s]%s", render_type_idx(hdr, sub_types[1], depth + 1, false), elem)
		}
		if t.elem_count_len > 0 {
			return fmt.tprintf("[%d]%s", t.elem_counts[0], elem)
		}
		return fmt.tprintf("[]%s", elem)
	case .Fixed_Capacity_Dynamic_Array:
		elem := ""
		if len(sub_types) > 0 { elem = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		if len(sub_types) > 1 && sub_types[1] != 0 {
			return fmt.tprintf("[dynamic; %s]%s", render_type_idx(hdr, sub_types[1], depth + 1, false), elem)
		}
		return fmt.tprintf("[dynamic; %d]%s", t.elem_counts[0], elem)
	case .Enumerated_Array:
		k := ""
		v := ""
		if len(sub_types) > 0 { k = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		if len(sub_types) > 1 { v = render_type_idx(hdr, sub_types[1], depth + 1, false) }
		return fmt.tprintf("[%s]%s", k, v)
	case .Map:
		k := ""
		v := ""
		if len(sub_types) > 0 { k = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		if len(sub_types) > 1 { v = render_type_idx(hdr, sub_types[1], depth + 1, false) }
		return fmt.tprintf("map[%s]%s", k, v)
	case .SOA_Struct_Fixed:
		elem := ""
		if len(sub_types) > 0 { elem = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		return fmt.tprintf("#soa[%d]%s", t.elem_counts[0], elem)
	case .SOA_Struct_Slice:
		elem := ""
		if len(sub_types) > 0 { elem = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		return fmt.tprintf("#soa[]%s", elem)
	case .SOA_Struct_Dynamic:
		elem := ""
		if len(sub_types) > 0 { elem = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		return fmt.tprintf("#soa[dynamic]%s", elem)
	case .SOA_Struct_Fixed_Capacity_Dynamic:
		elem := ""
		if len(sub_types) > 0 { elem = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		return fmt.tprintf("#soa[dynamic; %d]%s", t.elem_counts[0], elem)
	case .Simd_Vector:
		elem := ""
		if len(sub_types) > 0 { elem = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		return fmt.tprintf("#simd[%d]%s", t.elem_counts[0], elem)
	case .Matrix:
		elem := ""
		if len(sub_types) > 0 { elem = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		return fmt.tprintf("matrix[%d, %d]%s", t.elem_counts[0], t.elem_counts[1], elem)
	case .Relative_Pointer:
		p := ""
		b := ""
		if len(sub_types) > 0 { p = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		if len(sub_types) > 1 { b = render_type_idx(hdr, sub_types[1], depth + 1, false) }
		return fmt.tprintf("#relative(%s)%s", b, p)
	case .Relative_Multi_Pointer:
		p := ""
		b := ""
		if len(sub_types) > 0 { p = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		if len(sub_types) > 1 { b = render_type_idx(hdr, sub_types[1], depth + 1, false) }
		return fmt.tprintf("#relative(%s)%s", b, p)
	case .Bit_Set:
		flags := transmute(docfmt.Type_Flags_Bit_Set)t.flags
		elem := ""
		if len(sub_types) > 0 { elem = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		range_str := elem
		if .Range in flags && t.elem_count_len >= 2 {
			op := "..="
			if .Op_Lt in flags { op = "..<" }
			range_str = fmt.tprintf("%d%s%d", t.elem_counts[0], op, t.elem_counts[1])
		}
		if .Underlying_Type in flags && len(sub_types) > 1 && sub_types[1] != 0 {
			return fmt.tprintf("bit_set[%s; %s]", range_str, render_type_idx(hdr, sub_types[1], depth + 1, false))
		}
		return fmt.tprintf("bit_set[%s]", range_str)
	case .Bit_Field:
		b := strings.builder_make(context.temp_allocator)
		backing := ""
		if len(sub_types) > 0 { backing = render_type_idx(hdr, sub_types[0], depth + 1, false) }
		fmt.sbprintfln(&b, "bit_field %s {{", backing)
		for ei in t_ents {
			eidx := int(ei)
			if eidx <= 0 || eidx >= len(entities) { continue }
			fe := &entities[eidx]
			fname := docfmt.from_string(base, fe.name)
			ftype := render_type_idx(hdr, fe.type, depth + 1, false)
			bits := -int(fe.field_group_index)
			fmt.sbprintfln(&b, "\t%s: %s | %d,", fname, ftype, bits)
		}
		fmt.sbprint(&b, "}")
		return strings.to_string(b)
	case .Struct:
		return render_struct_type(hdr, t, depth)
	case .Union:
		return render_union_type(hdr, t, depth)
	case .Enum:
		return render_enum_type(hdr, t, depth)
	case .Parameters:
		return render_parameters(hdr, t, depth)
	case .Proc:
		return render_proc_type(hdr, t, depth)
	}
	return ""
}

render_struct_type :: proc(hdr: ^docfmt.Header, t: ^docfmt.Type, depth: int) -> string {
	base := &hdr.base
	flags := transmute(docfmt.Type_Flags_Struct)t.flags
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprint(&b, "struct")
	if t.polymorphic_params != 0 {
		fmt.sbprint(&b, "(")
		fmt.sbprint(&b, render_type_idx(hdr, t.polymorphic_params, depth + 1, false))
		fmt.sbprint(&b, ")")
	}
	if .Packed in flags { fmt.sbprint(&b, " #packed") }
	if .Raw_Union in flags { fmt.sbprint(&b, " #raw_union") }
	if .All_Or_None in flags { fmt.sbprint(&b, " #all_or_none") }
	if ca := strings.trim_space(docfmt.from_string(base, t.custom_align)); ca != "" {
		fmt.sbprintf(&b, " #align(%s)", ca)
	}
	append_where_clauses(&b, base, t.where_clauses)

	t_ents := docfmt.from_array(base, t.entities)
	tags := docfmt.from_array(base, t.tags)
	entities := docfmt.from_array(base, hdr.entities)
	if len(t_ents) == 0 {
		fmt.sbprint(&b, " {}")
		return strings.to_string(b)
	}
	if depth > 0 && len(t_ents) <= 3 {
		fmt.sbprint(&b, " {")
		for ei, i in t_ents {
			eidx := int(ei)
			if eidx <= 0 || eidx >= len(entities) { continue }
			fe := &entities[eidx]
			if i > 0 { fmt.sbprint(&b, ", ") }
			fmt.sbprint(&b, format_field(hdr, fe, depth + 1))
		}
		fmt.sbprint(&b, "}")
		return strings.to_string(b)
	}
	fmt.sbprintln(&b, " {")
	for ei, i in t_ents {
		eidx := int(ei)
		if eidx <= 0 || eidx >= len(entities) { continue }
		fe := &entities[eidx]
		fmt.sbprint(&b, "\t")
		fmt.sbprint(&b, format_field(hdr, fe, depth + 1))
		if i < len(tags) {
			tag := strings.trim_space(docfmt.from_string(base, tags[i]))
			if tag != "" {
				fmt.sbprintf(&b, " %s", tag)
			}
		}
		fmt.sbprintln(&b, ",")
	}
	fmt.sbprint(&b, "}")
	return strings.to_string(b)
}

render_union_type :: proc(hdr: ^docfmt.Header, t: ^docfmt.Type, depth: int) -> string {
	base := &hdr.base
	flags := transmute(docfmt.Type_Flags_Union)t.flags
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprint(&b, "union")
	if t.polymorphic_params != 0 {
		fmt.sbprint(&b, "(")
		fmt.sbprint(&b, render_type_idx(hdr, t.polymorphic_params, depth + 1, false))
		fmt.sbprint(&b, ")")
	}
	if .No_Nil in flags { fmt.sbprint(&b, " #no_nil") }
	if .Maybe in flags { fmt.sbprint(&b, " #maybe") }
	if ca := strings.trim_space(docfmt.from_string(base, t.custom_align)); ca != "" {
		fmt.sbprintf(&b, " #align(%s)", ca)
	}
	append_where_clauses(&b, base, t.where_clauses)

	sub_types := docfmt.from_array(base, t.types)
	if len(sub_types) == 0 {
		fmt.sbprint(&b, " {}")
		return strings.to_string(b)
	}
	if depth > 0 || len(sub_types) <= 3 {
		fmt.sbprint(&b, " {")
		for st, i in sub_types {
			if i > 0 { fmt.sbprint(&b, ", ") }
			fmt.sbprint(&b, render_type_idx(hdr, st, depth + 1, false))
		}
		fmt.sbprint(&b, "}")
		return strings.to_string(b)
	}
	fmt.sbprintln(&b, " {")
	for st in sub_types {
		fmt.sbprintfln(&b, "\t%s,", render_type_idx(hdr, st, depth + 1, false))
	}
	fmt.sbprint(&b, "}")
	return strings.to_string(b)
}

render_enum_type :: proc(hdr: ^docfmt.Header, t: ^docfmt.Type, depth: int) -> string {
	base := &hdr.base
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprint(&b, "enum")
	sub_types := docfmt.from_array(base, t.types)
	if len(sub_types) > 0 && sub_types[0] != 0 {
		fmt.sbprintf(&b, " %s", render_type_idx(hdr, sub_types[0], depth + 1, false))
	}
	t_ents := docfmt.from_array(base, t.entities)
	entities := docfmt.from_array(base, hdr.entities)
	if len(t_ents) == 0 {
		fmt.sbprint(&b, " {}")
		return strings.to_string(b)
	}
	fmt.sbprintln(&b, " {")
	for ei in t_ents {
		eidx := int(ei)
		if eidx <= 0 || eidx >= len(entities) { continue }
		fe := &entities[eidx]
		fname := docfmt.from_string(base, fe.name)
		finit := strings.trim_space(docfmt.from_string(base, fe.init_string))
		if finit != "" {
			fmt.sbprintfln(&b, "\t%s = %s,", fname, finit)
		} else {
			fmt.sbprintfln(&b, "\t%s,", fname)
		}
	}
	fmt.sbprint(&b, "}")
	return strings.to_string(b)
}

render_proc_type :: proc(hdr: ^docfmt.Header, t: ^docfmt.Type, depth: int) -> string {
	base := &hdr.base
	flags := transmute(docfmt.Type_Flags_Proc)t.flags
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprint(&b, "proc")
	cc := strings.trim_space(docfmt.from_string(base, t.calling_convention))
	if cc != "" && cc != "odin" {
		fmt.sbprintf(&b, " %q", cc)
	}
	sub_types := docfmt.from_array(base, t.types)
	params := ""
	if len(sub_types) > 0 && sub_types[0] != 0 {
		params = render_type_idx(hdr, sub_types[0], depth + 1, false)
	}
	fmt.sbprintf(&b, "(%s)", params)

	if .Diverging in flags {
		fmt.sbprint(&b, " -> !")
	} else if len(sub_types) > 1 && sub_types[1] != 0 {
		res := render_type_idx(hdr, sub_types[1], depth + 1, false)
		if res != "" {
			if strings.contains(res, ",") || strings.contains(res, ":") {
				fmt.sbprintf(&b, " -> (%s)", res)
			} else {
				fmt.sbprintf(&b, " -> %s", res)
			}
		}
	}
	if .Optional_Ok in flags {
		fmt.sbprint(&b, " #optional_ok")
	}
	return strings.to_string(b)
}

render_parameters :: proc(hdr: ^docfmt.Header, t: ^docfmt.Type, depth: int) -> string {
	base := &hdr.base
	t_ents := docfmt.from_array(base, t.entities)
	entities := docfmt.from_array(base, hdr.entities)
	parts := make([dynamic]string, 0, len(t_ents), context.temp_allocator)
	for ei in t_ents {
		eidx := int(ei)
		if eidx <= 0 || eidx >= len(entities) { continue }
		append(&parts, format_field(hdr, &entities[eidx], depth + 1))
	}
	return strings.join(parts[:], ", ", context.temp_allocator)
}

format_field :: proc(hdr: ^docfmt.Header, fe: ^docfmt.Entity, depth: int) -> string {
	base := &hdr.base
	b := strings.builder_make(context.temp_allocator)
	if .Param_Using in fe.flags { fmt.sbprint(&b, "using ") }
	if .Field_Subtype in fe.flags { fmt.sbprint(&b, "#subtype ") }
	if .Param_Const in fe.flags { fmt.sbprint(&b, "#const ") }
	if .Param_Any_Int in fe.flags { fmt.sbprint(&b, "#any_int ") }
	if .Param_By_Ptr in fe.flags { fmt.sbprint(&b, "#by_ptr ") }
	if .Param_No_Alias in fe.flags { fmt.sbprint(&b, "#no_alias ") }
	if .Param_No_Broadcast in fe.flags { fmt.sbprint(&b, "#no_broadcast ") }
	if .Param_Auto_Cast in fe.flags { fmt.sbprint(&b, "auto_cast ") }

	name := docfmt.from_string(base, fe.name)
	type_str := render_type_idx(hdr, fe.type, depth, false)
	init := strings.trim_space(docfmt.from_string(base, fe.init_string))

	if name != "" {
		fmt.sbprint(&b, name)
		if type_str != "" {
			if .Param_Ellipsis in fe.flags {
				fmt.sbprintf(&b, ": ..%s", type_str)
			} else if .Param_CVararg in fe.flags {
				fmt.sbprintf(&b, ": #c_vararg %s", type_str)
			} else {
				fmt.sbprintf(&b, ": %s", type_str)
			}
		}
		if init != "" {
			fmt.sbprintf(&b, " = %s", init)
		}
	} else if type_str != "" {
		fmt.sbprint(&b, type_str)
	}
	return strings.to_string(b)
}

append_where_clauses :: proc(b: ^strings.Builder, base: ^docfmt.Header_Base, arr: docfmt.Array(docfmt.String)) {
	clauses := docfmt.from_array(base, arr)
	if len(clauses) == 0 { return }
	parts := make([dynamic]string, 0, len(clauses), context.temp_allocator)
	for c in clauses {
		s := strings.trim_space(docfmt.from_string(base, c))
		if s != "" {
			append(&parts, s)
		}
	}
	if len(parts) > 0 {
		fmt.sbprintf(b, " where %s", strings.join(parts[:], ", ", context.temp_allocator))
	}
}

format_doc_comment :: proc(raw: string) -> string {
	lines := strings.split_lines(raw, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	for line, i in lines {
		if i > 0 { fmt.sbprintln(&b) }
		fmt.sbprint(&b, escape_md_prose(strings.trim_right(line, " \t")))
	}
	return strings.to_string(b)
}

escape_md_prose :: proc(s: string) -> string {
	// Keep markdown inline code intact while neutralizing raw HTML angle brackets outside backticks.
	b := strings.builder_make(context.temp_allocator)
	in_code := false
	for ch in s {
		if ch == '`' {
			in_code = !in_code
			strings.write_byte(&b, '`')
			continue
		}
		if !in_code && ch == '<' {
			strings.write_string(&b, "&lt;")
		} else if !in_code && ch == '>' {
			strings.write_string(&b, "&gt;")
		} else {
			strings.write_rune(&b, ch)
		}
	}
	return strings.to_string(b)
}

escape_table_cell :: proc(s: string) -> string {
	out, _ := strings.replace_all(s, "|", "\\|", context.temp_allocator)
	out, _ = strings.replace_all(out, "\n", " ", context.temp_allocator)
	return escape_md_prose(out)
}
