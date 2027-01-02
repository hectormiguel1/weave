#+test
package containerfs
import w ".."
import "core:testing"

@(test)
handle_pins_version_and_blob :: proc(t: ^testing.T) {
	testing.expect_value(t, w.run(proc() -> w.Error {
			c: Container
			mount_empty(&c) or_return
			fs := filesystem(&c)
			edit, err := fs->open("foo", .Create)
			if err != .None {return err}
			defer {if edit != nil {_ = edit->close()}}
			edit->write_at(transmute([]byte)string("abcdef"), 0).err or_return
			b, e := fs->async_load("foo")->await()
			if e != .None {return e}
			sub, se := b->slice(1, 4)
			b->release()
			if se != .None {return se}
			f, fe := fs->open("foo")
			if fe != .None {return fe}
			dst: [6]byte
			a := f->async_read_at(dst[:3], 0)
			z := f->async_read_at(dst[3:], 3)
			if f->close() != .Busy {return .Invalid}
			_, werr := edit->async_write_at(transmute([]byte)string("TEST"), 0)->await()
			if werr != .None {return werr}
			if n, r := a->await(); n != 3 || r != .None {return .Invalid}
			if n, r := z->await(); n != 3 || r != .None {return .Invalid}
			if string(dst[:]) != "abcdef" {return .IO}
			f->close() or_return
			edit->read_at(dst[:], 0).err or_return
			if string(dst[:]) != "TESTef" {return .IO}
			edit->close() or_return
			edit = nil
			if unmount(&c) != .Busy || string(sub.bytes) != "bcd" {return .Invalid}
			sub->release()
			return unmount(&c)
		}, w.Options{workers = 1}), w.Error.None)
}

@(test)
walker_nested :: proc(t: ^testing.T) {
	testing.expect_value(t, w.run(proc() -> w.Error {
			c: Container
			mount_empty(&c) or_return
			defer unmount(&c)
			fs := filesystem(&c)
			fs->mkdir_all("d/inner") or_return
			fs->create_file("d/inner/f") or_return
			it := fs->walk(".", {recursive = true})
			defer it->close()
			entry: w.Walk_Entry
			for path in ([3]string{"d", "d/inner", "d/inner/f"}) {
				if !it->next(&entry) || entry.path != path {return .Invalid}
			}
			if it->next(&entry) {return .Invalid}
			return it.err
		}), w.Error.None)
}
