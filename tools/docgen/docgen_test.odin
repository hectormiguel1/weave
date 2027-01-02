#+test
package main

import docfmt "core:odin/doc-format"
import "core:flags"
import "core:mem"
import "core:testing"

@(test)
test_parse_args :: proc(t: ^testing.T) {
	opts, err := parse_args({})
	testing.expect(t, err == nil)
	testing.expect_value(t, opts.out, DEFAULT_OUT_DIR)
	testing.expect_value(t, opts.repo_url, DEFAULT_REPO_URL)
	testing.expect_value(t, opts.odin, "")
	testing.expect_value(t, opts.check, false)

	opts, err = parse_args({"--out", "custom/out", "--check", "--odin=/bin/odin", "--repo-url", "https://example.com/repo/"})
	testing.expect(t, err == nil)
	testing.expect_value(t, opts.out, "custom/out")
	testing.expect_value(t, opts.check, true)
	testing.expect_value(t, opts.odin, "/bin/odin")
	testing.expect_value(t, opts.repo_url, "https://example.com/repo")

	_, err = parse_args({"--help"})
	_, is_help := err.(flags.Help_Request)
	testing.expect(t, is_help)

	_, err = parse_args({"-h"})
	_, is_help = err.(flags.Help_Request)
	testing.expect(t, is_help)

	for bad in ([][]string{{"--unknown"}, {"--out"}, {"--out="}, {"extra"}}) {
		_, err = parse_args(bad)
		testing.expectf(t, err != nil, "docgen accepted: %v", bad)
	}
}

@(test)
test_validate_header_rejects_bad_inputs :: proc(t: ^testing.T) {
	short := []byte{1, 2, 3}
	_, err := validate_header(short)
	testing.expect_value(t, err, Doc_Error.Header_Too_Small)

	buf := make([]byte, size_of(docfmt.Header))
	defer delete(buf)
	hdr := (^docfmt.Header)(raw_data(buf))
	copy(hdr.magic[:], "notdoc!!\x00")
	hdr.version = docfmt.Version_Type_Default
	hdr.total_size = u32le(len(buf))
	hdr.header_size = u32le(size_of(docfmt.Header))
	_, err = validate_header(buf)
	testing.expect_value(t, err, Doc_Error.Invalid_Magic)

	copy(hdr.magic[:], docfmt.Magic_String)
	hdr.version.major = 99
	_, err = validate_header(buf)
	testing.expect_value(t, err, Doc_Error.Invalid_Version)

	hdr.version = docfmt.Version_Type_Default
	hdr.total_size = u32le(len(buf) + 16)
	_, err = validate_header(buf)
	testing.expect_value(t, err, Doc_Error.Data_Too_Small)

	hdr.total_size = u32le(len(buf))
	hdr.header_size = u32le(size_of(docfmt.Header_Base))
	_, err = validate_header(buf)
	testing.expect_value(t, err, Doc_Error.Invalid_Header_Size)

	hdr.header_size = u32le(size_of(docfmt.Header))
	hdr.entities = docfmt.Array(docfmt.Entity){offset = u32le(len(buf)), length = 1}
	_, err = validate_header(buf)
	testing.expect_value(t, err, Doc_Error.Table_Out_Of_Bounds)
}

@(test)
test_validate_header_accepts_valid_minimal :: proc(t: ^testing.T) {
	buf := make([]byte, size_of(docfmt.Header))
	defer delete(buf)
	hdr := (^docfmt.Header)(raw_data(buf))
	copy(hdr.magic[:], docfmt.Magic_String)
	hdr.version = docfmt.Version_Type_Default
	hdr.total_size = u32le(len(buf))
	hdr.header_size = u32le(size_of(docfmt.Header))
	got, err := validate_header(buf)
	testing.expect_value(t, err, Doc_Error.None)
	testing.expect(t, got != nil)
}

@(test)
test_markdown_escaping :: proc(t: ^testing.T) {
	testing.expect_value(t, escape_md_prose("a < b and c > d"), "a &lt; b and c &gt; d")
	testing.expect_value(t, escape_md_prose("use `f->await()` safely"), "use `f->await()` safely")
	testing.expect_value(t, escape_table_cell("a | b\nc < d"), "a \\| b c &lt; d")
}

test_append_str :: proc(buf: ^[dynamic]byte, s: string) -> docfmt.String {
	off := u32le(len(buf^))
	append(buf, ..transmute([]byte)s)
	return docfmt.String{offset = off, length = u32le(len(s))}
}

test_append_slice :: proc(buf: ^[dynamic]byte, vals: []$T) -> docfmt.Array(T) {
	for len(buf^) % align_of(T) != 0 { append(buf, 0) }
	off := u32le(len(buf^))
	for v in vals {
		val := v
		bytes := mem.ptr_to_bytes(&val)
		append(buf, ..bytes)
	}
	return docfmt.Array(T){offset = off, length = u32le(len(vals))}
}

@(test)
test_render_type_signatures_and_order :: proc(t: ^testing.T) {
	b := make([dynamic]byte, 0, 2048)
	defer delete(b)
	resize(&b, size_of(docfmt.Header))

	s_int := test_append_str(&b, "int")
	s_x := test_append_str(&b, "x")
	s_alpha := test_append_str(&b, "alpha")
	s_zeta := test_append_str(&b, "zeta")
	s_skip := test_append_str(&b, "helper_in_test")
	s_pkg := test_append_str(&b, "/repo/pkg")
	s_src_file := test_append_str(&b, "/repo/pkg/api.odin")
	s_test_file := test_append_str(&b, "/repo/pkg/api_test.odin")

	files := []docfmt.File{
		{},
		{pkg = 1, name = s_src_file},
		{pkg = 1, name = s_test_file},
	}
	files_arr := test_append_slice(&b, files)

	t_list := make([]docfmt.Type, 4)
	t_list[1] = docfmt.Type{kind = .Basic, name = s_int}
	t_list[2] = docfmt.Type{kind = .Slice, types = test_append_slice(&b, []docfmt.Type_Index{1})}

	e_list := make([]docfmt.Entity, 5)
	e_list[1] = docfmt.Entity{kind = .Variable, name = s_x, type = 2, pos = {file = 1, line = 10}}
	e_list[2] = docfmt.Entity{kind = .Constant, name = s_zeta, pos = {file = 1, line = 20}}
	e_list[3] = docfmt.Entity{kind = .Constant, name = s_alpha, pos = {file = 1, line = 30}}
	e_list[4] = docfmt.Entity{kind = .Constant, name = s_skip, pos = {file = 2, line = 40}}
	defer delete(t_list)
	defer delete(e_list)

	t_list[3] = docfmt.Type{kind = .Parameters, entities = test_append_slice(&b, []docfmt.Entity_Index{1})}
	types_arr := test_append_slice(&b, t_list)
	ents_arr := test_append_slice(&b, e_list)

	entries := []docfmt.Scope_Entry{
		{name = s_zeta, entity = 2},
		{name = s_skip, entity = 4},
		{name = s_alpha, entity = 3},
	}
	entries_arr := test_append_slice(&b, entries)
	pkgs := []docfmt.Pkg{
		{},
		{fullpath = s_pkg, entries = entries_arr},
	}
	pkgs_arr := test_append_slice(&b, pkgs)

	hdr := (^docfmt.Header)(raw_data(b[:]))
	copy(hdr.magic[:], docfmt.Magic_String)
	hdr.version = docfmt.Version_Type_Default
	hdr.header_size = u32le(size_of(docfmt.Header))
	hdr.total_size = u32le(len(b))
	hdr.files = files_arr
	hdr.types = types_arr
	hdr.entities = ents_arr
	hdr.pkgs = pkgs_arr

	checked, err := validate_header(b[:])
	testing.expect_value(t, err, Doc_Error.None)
	testing.expect_value(t, render_type_idx(checked, 2, 0, false), "[]int")
	testing.expect_value(t, render_type_idx(checked, 3, 0, false), "x: []int")

	pkg := find_target_pkg(checked, "/repo/pkg")
	testing.expect(t, pkg != nil)
	group := group_pkg_entities(checked, pkg)
	testing.expect_value(t, len(group.constants), 2)
	testing.expect_value(t, docfmt.from_string(&checked.base, group.constants[0].name), "alpha")
	testing.expect_value(t, docfmt.from_string(&checked.base, group.constants[1].name), "zeta")
}
