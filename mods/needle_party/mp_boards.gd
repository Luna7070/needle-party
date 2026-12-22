extends Node

# Paint boards.
#
# A board is placed and taken down like any building, but what is drawn on it
# lived only on the screen of whoever drew it. Now a finished stroke, an
# erase or a wipe goes to everyone, and their board shows the same picture.
#
# Only what is drawn live travels. A board can also cycle through the
# drawings a player has kept, and that sketchbook is each player's own, so a
# board showing one of those is left alone rather than having the two players'
# boards pull the picture back and forth.
#
# A drawing can be large, so it goes out in pieces of about a kilobyte.
#
# (2026-12-21, F102) Up to game V19 a drawing was a list of strokes (`strokes`). Since V20 a board
# holds a picture (`picture`, an Image) and has no `strokes` at all: reading them as an Array is a
# null in a typed value, and in the game's release build that is a crash (signal 11). Any paint board
# in the yard crashed the host the moment a guest joined (public 1.3.1 and 1.3.2). Now a board is
# asked what it holds first, and pictures travel as the tiles that changed: small, and what the other
# player drew elsewhere on the board at the same moment stays.

const SCAN := 0.5
const SEND_DELAY := 0.3
const PIECE := 1000
const MAX_RAW := 4 << 20
const KEY_SLACK := 0.25

var mp: Node
var world: Node
var builds: Node
var _scan_t := 0.0
var _watched := {}   # board instance id -> true
var _due := {}       # board -> seconds until we send it
var _known := {}     # board instance id -> hash of the strokes last sent or received
var _applying := false
var _parts := {}     # "key|id" -> {n, raw, got: {i: bytes}}
var _next := 0
var _hold := {}      # board -> a picture that came while we were drawing on it (new boards: a list of words)

enum Kind { NONE, STROKES, PICTURE }
const TILE := 8             # px: the piece of a picture that is compared and sent (two strokes at once in one
                            # tile: one of them is lost, so it is about as wide as a stroke)
const BLOCK := 32           # px: looked at first, tiles only where a block differs
const MAX_SIDE := 4096      # px: a word with a larger picture is not taken
const AGAIN_DELAY := 1.5    # s of quiet before a whole picture goes out (a moved board, crossed words)
const LATE_MS := 15000      # a picture for a board we do not have yet is kept this long
const PER_FRAME := 32       # pieces per frame: a full picture (up to 1.4 MB) must not fill the send buffer
const CROSS_MS := 2000      # two players' words this close may have crossed: the host sends its picture
var _base := {}      # board instance id -> Image: the picture every player has (last sent or received)
var _again := {}     # board -> seconds until its whole picture goes to everybody
var _place := {}     # board instance id -> its key when we last looked (a moved board, a new one)
var _looked := false # the boards that were there at the start are known
var _late := {}      # key -> [[words], msec until]
var _last := {}      # host: board instance id -> [peer the last word came from (1: us), msec]
var _out: Array = [] # pieces waiting to go out: [peer (0: all), key, word id, i, n, raw size, bytes]
var _said_none := false


func start(mp_node: Node, world_node: Node) -> void:
	mp = mp_node
	world = world_node
	builds = world.get("builds")


func shutdown() -> void:
	_due.clear()
	_hold.clear()
	_parts.clear()
	_base.clear()
	_again.clear()
	_place.clear()
	_late.clear()
	_out.clear()
	_last.clear()
	_looked = false


# What this board holds. NONE: a game version we do not know; the board is left alone then.
func _kind(b: Object) -> int:
	if b.get("strokes") is Array:
		return Kind.STROKES
	if b.get("picture") is Image and b.has_method("_show_picture"):
		return Kind.PICTURE
	if not _said_none:
		_said_none = true
		if mp != null and is_instance_valid(mp) and mp.trace != null:
			mp.trace.note("paint boards: neither strokes nor a picture in this game, left alone")
	return Kind.NONE


# A kept drawing from this player's own sketchbook is on it: not ours to push.
func _is_kept(b: Object) -> bool:
	var id: Variant = b.get("shown_id" if _kind(b) == Kind.PICTURE else "showing")
	return id is int and int(id) >= 0 and not bool(b.get("drafting"))


func _boards() -> Array:
	if builds == null or not is_instance_valid(builds):
		return []
	var arr: Variant = builds.get("paint_boards")
	return arr if arr is Array else []


func _key(b: Node3D) -> String:
	var p := b.global_position
	return "%.2f,%.2f,%.2f" % [p.x, p.y, p.z]


# stopwatch: anything over 4 ms in one frame goes into mp_trace.log by name
func _process(delta: float) -> void:
	var t0 := Time.get_ticks_usec()
	_process_inner(delta)
	if mp != null and is_instance_valid(mp):
		mp.perf("boards", Time.get_ticks_usec() - t0)


func _process_inner(delta: float) -> void:
	if mp == null or not mp.active() or multiplayer.multiplayer_peer == null:
		return
	_scan_t += delta
	if _scan_t >= SCAN:
		_scan_t = 0.0
		for b in _boards():
			if is_instance_valid(b) and b.has_signal("drawing_changed"):
				var id: int = b.get_instance_id()
				if not _watched.has(id):
					_watched[id] = true
					b.drawing_changed.connect(_on_changed.bind(b))
		_look_places()
	for b in _due.keys():
		_due[b] = float(_due[b]) - delta
		if float(_due[b]) <= 0.0:
			_due.erase(b)
			if is_instance_valid(b):
				# a new board's picture is not swapped under a stroke that has begun meanwhile
				if _hold.has(b) and not (_kind(b) == Kind.PICTURE and _drawing(b)):
					_take_held(b)
				_send(b, 0)
	for b in _again.keys():
		_again[b] = float(_again[b]) - delta
		if not is_instance_valid(b):
			_again.erase(b)
		elif float(_again[b]) <= 0.0 and not _due.has(b) and not _hold.has(b) and not _drawing(b):
			_again.erase(b)
			_send_picture(b, 0, true)
	for b in _hold.keys():
		if not is_instance_valid(b):
			_hold.erase(b)
		elif not _due.has(b) and not _drawing(b):
			_take_held(b)
			_send(b, 0)
	if not _out.is_empty():
		_flush_out()


func _flush_out() -> void:
	var peers := multiplayer.get_peers()
	var k := 0
	while k < _out.size() and k < PER_FRAME:
		var m: Array = _out[k]
		k += 1
		var pid: int = m[0]
		if pid == 0:
			mp._rx_board.rpc(m[1], m[2], m[3], m[4], m[5], m[6])
		elif peers.has(pid):
			mp._rx_board.rpc_id(pid, m[1], m[2], m[3], m[4], m[5], m[6])
	_out = _out.slice(k)


func _on_changed(b: Node) -> void:
	if _applying or not is_instance_valid(b):
		return
	if _kind(b) == Kind.NONE or _is_kept(b):
		return
	# wait for the stroke to settle, a wipe and a redraw often come together
	_due[b] = SEND_DELAY


func _send(b: Node, pid: int) -> void:
	var kind := _kind(b)
	if kind == Kind.PICTURE:
		_send_picture(b, pid)
		return
	if kind != Kind.STROKES:
		return
	var strokes: Array = b.get("strokes")
	var h := hash(strokes)
	if pid == 0 and int(_known.get(b.get_instance_id(), 0)) == h:
		return
	_known[b.get_instance_id()] = h
	_send_word(b, pid, strokes)


func _send_word(b: Node, pid: int, word: Variant) -> void:
	var raw := var_to_bytes(word)
	var packed := raw.compress(FileAccess.COMPRESSION_ZSTD)
	_next += 1
	var id := multiplayer.get_unique_id() * 100000 + _next
	var n := int(ceil(float(packed.size()) / PIECE))
	for i in maxi(n, 1):
		var piece := packed.slice(i * PIECE, mini((i + 1) * PIECE, packed.size()))
		_out.append([pid, _key(b as Node3D), id, i, maxi(n, 1), raw.size(), piece])


# Host: a player just came in, show them every board as it is.
func send_all(pid: int) -> void:
	for b in _boards():
		if not is_instance_valid(b):
			continue
		match _kind(b):
			Kind.STROKES:
				if not (b.get("strokes") as Array).is_empty():
					_send(b, pid)
			Kind.PICTURE:
				# what the others do not have yet goes to them first: after this everybody has this picture
				if _due.has(b):
					_due.erase(b)
					_send_picture(b, 0)
				# an empty one too: the guest's session folder may still hold an old picture for it
				if not _is_kept(b):
					_send_picture(b, pid)


func on_piece(key: String, id: int, i: int, n: int, raw_size: int, piece: PackedByteArray) -> void:
	if n <= 0 or n > 4096 or raw_size <= 0 or raw_size > MAX_RAW:
		return
	var slot := "%s|%d" % [key, id]
	var e: Dictionary = _parts.get(slot, {"n": n, "raw": raw_size, "got": {}})
	(e["got"] as Dictionary)[i] = piece
	_parts[slot] = e
	if (e["got"] as Dictionary).size() < n:
		return
	_parts.erase(slot)
	var packed := PackedByteArray()
	for k in n:
		if not (e["got"] as Dictionary).has(k):
			return
		packed.append_array((e["got"] as Dictionary)[k])
	var strokes: Variant = bytes_to_var(packed.decompress(raw_size, FileAccess.COMPRESSION_ZSTD))
	if strokes is Dictionary:
		var at := _board_at(key)
		if at == null:
			var kept: Array = _late[key][0] if _late.has(key) else []   # its building row is still on the way
			kept.append(strokes)
			_late[key] = [kept, Time.get_ticks_msec() + LATE_MS]
		else:
			_take_picture(at, strokes, multiplayer.get_remote_sender_id())
		return
	if not (strokes is Array):
		return
	var b := _board_at(key)
	if b == null or _kind(b) != Kind.STROKES:
		return
	# A picture replaces the whole list: our stroke waiting to go out, or the one
	# under our pen, would be gone. Keep it until we are done and then join them.
	if _due.has(b) or _drawing(b):
		_hold[b] = strokes
		return
	_show(b, strokes)


func _show(b: Node, strokes: Array) -> void:
	_known[b.get_instance_id()] = hash(strokes)
	_applying = true
	b.set_picture(strokes)
	_applying = false


func _drawing(b: Node) -> bool:
	if _kind(b) == Kind.PICTURE:
		return bool(b.get("_stroking")) or bool(b.get("_busy"))
	if bool(b.get("_was_painting")) or bool(b.get("_was_erasing")):
		return true
	var pen: Variant = b.get("_live")
	if pen is Array or pen is Dictionary:
		return not pen.is_empty()
	return pen != null


# What came meanwhile, plus what we drew that it does not have.
func _take_held(b: Node) -> void:
	if _kind(b) != Kind.STROKES:
		var words: Array = _hold[b]
		_hold.erase(b)
		for w in words:
			_put_picture(b, w)
		return
	var theirs: Array = _hold[b]
	_hold.erase(b)
	var seen := {}
	for stroke in theirs:
		seen[hash(stroke)] = true
	var both: Array = theirs.duplicate()
	for stroke in (b.get("strokes") as Array):
		if not seen.has(hash(stroke)):
			both.append(stroke)
	_show(b, both)
	if both.size() != theirs.size():
		_known.erase(b.get_instance_id())  # so _send tells them about ours


func _board_at(key: String) -> Node:
	var xyz := key.split(",")
	if xyz.size() != 3:
		return null
	var at := Vector3(float(xyz[0]), float(xyz[1]), float(xyz[2]))
	var best: Node = null
	var best_d := KEY_SLACK * KEY_SLACK
	for b in _boards():
		if not is_instance_valid(b) or not (b as Node3D).is_inside_tree():
			continue
		var d := (b as Node3D).global_position.distance_squared_to(at)
		if d < best_d:
			best_d = d
			best = b
	return best


# ---------------------------------------------------------------- pictures (game V20 and later)

# A board that was moved, or came back in another place, is a new board for the others: their copy of
# it is built from its row, and the row only names a picture file they do not have. Whoever moved it
# sends the picture. Boards that came with the other player's word are only noted (note_places).
func _look_places() -> void:
	var ws: Variant = mp.world_sync
	if ws != null and is_instance_valid(ws) and bool(ws.get("_applying_builds")):
		return
	for b in _boards():
		if not is_instance_valid(b) or not (b as Node3D).is_inside_tree():
			continue
		var id: int = b.get_instance_id()
		var k := _key(b as Node3D)
		if _place.get(id) == k:
			continue
		_place[id] = k
		if _looked and _kind(b) == Kind.PICTURE and not bool(b.get("blank")) and not _is_kept(b):
			_again[b] = AGAIN_DELAY
	_looked = true
	for id in _base.keys():
		if not is_instance_id_valid(id):   # taken down: its picture (1.4 MB) goes too
			_base.erase(id)
			_place.erase(id)
			_last.erase(id)
	var now := Time.get_ticks_msec()
	for k in _late.keys():
		var b := _board_at(k)
		if b != null:
			var words: Array = _late[k][0]
			_late.erase(k)
			for w in words:
				_take_picture(b, w, 0)
		elif now > int(_late[k][1]):
			_late.erase(k)


# The other player's buildings are in: their boards are not ours to send.
func note_places() -> void:
	for b in _boards():
		if is_instance_valid(b) and (b as Node3D).is_inside_tree():
			_place[b.get_instance_id()] = _key(b as Node3D)


func _rgba(im: Image) -> Image:
	var c := Image.new()
	c.copy_from(im)
	if c.is_compressed():
		c.decompress()
	if c.has_mipmaps():
		c.clear_mipmaps()
	if c.get_format() != Image.FORMAT_RGBA8:
		c.convert(Image.FORMAT_RGBA8)
	return c


func _blank_like(b: Node, w: int, h: int) -> Image:
	if b.has_method("blank_image"):
		var im: Variant = b.call("blank_image")
		if im is Image and (im as Image).get_width() == w and (im as Image).get_height() == h:
			return _rgba(im)
	var c := Image.create_empty(w, h, false, Image.FORMAT_RGBA8)
	c.fill(Color.WHITE)
	return c


# The tiles in which two pictures of one size differ.
func _tiles(a: Image, b: Image) -> Array[Rect2i]:
	var out: Array[Rect2i] = []
	var w := a.get_width()
	var h := a.get_height()
	if a.get_data() == b.get_data():
		return out
	for y in range(0, h, BLOCK):
		var bh := mini(BLOCK, h - y)
		var row := Rect2i(0, y, w, bh)
		if a.get_region(row).get_data() == b.get_region(row).get_data():
			continue
		for x in range(0, w, BLOCK):
			var block := Rect2i(x, y, mini(BLOCK, w - x), bh)
			var ba := a.get_region(block)
			var bb := b.get_region(block)
			if ba.get_data() == bb.get_data():
				continue
			for ty in range(0, block.size.y, TILE):
				for tx in range(0, block.size.x, TILE):
					var r := Rect2i(tx, ty, mini(TILE, block.size.x - tx), mini(TILE, block.size.y - ty))
					if ba.get_region(r).get_data() != bb.get_region(r).get_data():
						out.append(Rect2i(x + tx, y + ty, r.size.x, r.size.y))
	return out


# Our picture to everybody (pid 0: what changed since the last word, or all of it), or all of it to
# one guest.
func _send_picture(b: Node, pid: int, all := false) -> void:
	if _kind(b) != Kind.PICTURE:
		return
	var id := b.get_instance_id()
	if pid == 0 and mp.players.size() < 2:
		_base.erase(id)   # nobody there: the next guest gets the whole picture (send_all)
		return
	var whole := pid > 0 or all
	var im := _rgba(b.get("picture"))
	var w := im.get_width()
	var h := im.get_height()
	var old: Variant = _base.get(id)
	var word := {"w": w, "h": h, "blank": bool(b.get("blank"))}
	if not (old is Image) or (old as Image).get_width() != w or (old as Image).get_height() != h:
		whole = true
	if not whole:
		var rects := _tiles(im, old)
		if rects.is_empty():
			return
		if not bool(word["blank"]):
			var at := PackedInt32Array()
			var px := PackedByteArray()
			for r in rects:
				at.append(r.position.x)
				at.append(r.position.y)
				px.append_array(im.get_region(r).get_data())
			word["at"] = at
			word["px"] = px
	elif not bool(word["blank"]):
		word["px"] = im.get_data()
	_base[id] = im
	if pid == 0 and mp.is_host:
		if all:
			_last[id] = [1, Time.get_ticks_msec()]   # a word that comes now was made before this picture
		else:
			_crossed(b, 1)
	_send_word(b, pid, word)


# Host: words of two players for one board close together may have crossed on the way, and each would
# keep the other's picture. The host's picture then goes to everybody once more.
func _crossed(b: Node, from: int) -> void:
	var id := b.get_instance_id()
	var now := Time.get_ticks_msec()
	var was: Variant = _last.get(id)
	_last[id] = [from, now]
	if was is Array and int(was[0]) != from and now - int(was[1]) < CROSS_MS:
		_again[b] = AGAIN_DELAY


func _take_picture(b: Node, word: Dictionary, from: int) -> void:
	if _kind(b) != Kind.PICTURE:
		return
	if mp.is_host and from > 1:
		_crossed(b, from)
	if _hold.has(b) or _drawing(b):
		if not _hold.has(b):
			_hold[b] = []
		(_hold[b] as Array).append(word)
		return
	_put_picture(b, word)


# Their word onto our board. What we drew and have not sent yet stays on top of it.
func _put_picture(b: Node, word: Dictionary) -> void:
	if _kind(b) != Kind.PICTURE or not (word.get("w") is int) or not (word.get("h") is int):
		return
	var ours := _rgba(b.get("picture"))
	var w := ours.get_width()
	var h := ours.get_height()
	if int(word["w"]) != w or int(word["h"]) != h or w > MAX_SIDE or h > MAX_SIDE:
		return
	var id := b.get_instance_id()
	var base: Image = _base[id] if _base.get(id) is Image and (_base[id] as Image).get_size() == ours.get_size() \
		else _blank_like(b, w, h)
	var mine: Array[Rect2i] = []
	if not _is_kept(b):
		mine = _tiles(ours, base)
	var next: Image = null
	var blank: bool = word.get("blank") == true
	var px: Variant = word.get("px")
	var at: Variant = word.get("at")
	if blank:
		next = _blank_like(b, w, h)
	elif px is PackedByteArray and at is PackedInt32Array:
		next = _rgba(base)
		var from := 0
		for i in range(0, (at as PackedInt32Array).size() - 1, 2):
			var x: int = at[i]
			var y: int = at[i + 1]
			if x < 0 or y < 0 or x >= w or y >= h:
				return
			var r := Rect2i(x, y, mini(TILE, w - x), mini(TILE, h - y))
			var n := r.size.x * r.size.y * 4
			if from + n > (px as PackedByteArray).size():
				return
			next.blit_rect(Image.create_from_data(r.size.x, r.size.y, false, Image.FORMAT_RGBA8,
				(px as PackedByteArray).slice(from, from + n)), Rect2i(Vector2i.ZERO, r.size), r.position)
			from += n
	elif px is PackedByteArray and (px as PackedByteArray).size() == w * h * 4:
		next = Image.create_from_data(w, h, false, Image.FORMAT_RGBA8, px)
	if next == null:
		return
	_base[id] = _rgba(next)
	_place[id] = _key(b as Node3D)   # the picture is theirs: nothing to tell them about this board
	for r in mine:
		next.blit_rect(ours, r, r.position)
	blank = blank and mine.is_empty()
	_applying = true
	b.set("picture", next)
	b.set("blank", blank)
	b.set("shown_id", -1)
	b.set("drafting", not blank)
	b.set("_base_due", true)    # the game's brush paints on from this picture, not from its last own one
	b.set("_file_dirty", true)  # the host's save writes it
	b.call("_show_picture")
	if b.has_method("_reset_history"):
		b.call("_reset_history")   # an undo would take the other player's strokes away
	_applying = false
	if not mine.is_empty() and not _due.has(b):
		_due[b] = SEND_DELAY
