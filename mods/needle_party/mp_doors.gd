extends Node

# (F61, #34) What waits at a machine's input door, for the guests.
#
# A machine works out "WRONG LOAD: take the bucket off" (or "WRONG BELT") from the item that rides
# to its input belt's door and is refused there. On a guest the host's items are frozen copies put
# where the host's moves say (mp_props), so the guest's belts never carry them, and the guest's
# machine said "no eco bricks" (or nothing) while the host's said "wrong load". Measured: 0 same /
# 15 different (_test/door_load_alert_test.py).
#
# Now the host says which item waits at which belt door (belt key, item, place on the belt), only
# when that changes, and the guest puts a stand-in of that item on its own belt there, as a rider,
# so its own machine finds it and says the same as the host's.
#
# The stand-in is a bare body that is given the item's script only after it is in the tree, so the
# item's own setup never runs: no mesh, no collision shape, no group, no list (a hay wad would join
# the wad drawer, a bucket the standing containers). Nothing can see, hit, take or push it, it does
# not run, and it is not one of the yard's items (not in the prop list, not saved, not sent). Only
# its class, its name and its collision bits are the item's: what the machines' door checks read.
# The real copy stays where the host's moves put it. If the belt lets the stand-in go (rebuilt,
# taken down) it is put back on the next check while the host still says so, else it is freed.

const SCAN := 0.5          # host: look at the doors this often
const RESEND := 5.0        # host: the whole list again this often, even unchanged
const CHECK := 0.25        # guest: keep the stand-ins on their belts this often
const META_RIDER := "belt_rider"   # the game's mark on a body a belt carries
const MAX_ITEMS := 256

var mp: Node
var world: Node
var _scan_t := 0.0
var _resend_t := 0.0
var _sent: Array = []      # host: the list last sent
var _check_t := 0.0
var _stands := {}          # guest: key -> {e: entry, node: stand-in, rider: rider, belt: belt node}
var _rider_cls: Variant = false     # false = not looked up yet, null = not in this game build
var _scripts := {}         # item id -> [script, tool_id or null]
var stands_made := 0       # counters (dev command `call` on this node)
var stands_put := 0
var stands_back := 0
var sends := 0
var applied := 0


func start(mp_node: Node, world_node: Node) -> void:
	mp = mp_node
	world = world_node


func shutdown() -> void:
	for k in _stands.keys():
		_drop_stand(String(k))
	_stands.clear()
	_sent = []


func _belts_sync() -> Variant:
	var ws: Variant = mp.get("world_sync") if mp != null else null
	if ws == null or not is_instance_valid(ws):
		return null
	var bs: Variant = ws.get("belts_sync")
	return bs if bs != null and is_instance_valid(bs) else null


# stopwatch: anything over 4 ms in one frame goes into mp_trace.log by name
func _process(delta: float) -> void:
	var t0 := Time.get_ticks_usec()
	_process_inner(delta)
	if mp != null and is_instance_valid(mp):
		mp.perf("doors", Time.get_ticks_usec() - t0)


func _process_inner(delta: float) -> void:
	if mp == null or not mp.active() or multiplayer.multiplayer_peer == null:
		if not _stands.is_empty():
			shutdown()
		return
	if mp.is_host:
		_scan_t += delta
		_resend_t += delta
		if _scan_t < SCAN:
			return
		_scan_t = 0.0
		if multiplayer.get_peers().is_empty():
			_sent = []
			return
		var now := _scan()
		if now != _sent or _resend_t >= RESEND:
			_resend_t = 0.0
			_sent = now
			sends += 1
			mp._rx_door_items.rpc(now)
	else:
		_check_t += delta
		if _check_t >= CHECK:
			_check_t = 0.0
			_keep()


# ------------------------------------------------------------------ host

# Every belt with a door: what its door refuses and holds back right now (its own waiting rider, a
# feeder's, or one already inside the door). One entry per item: the belt that carries it, the
# item, where on that belt it rides, its reach and side, its collision bits, its needle.
func _scan() -> Array:
	var out: Array = []
	var bs: Variant = _belts_sync()
	if bs == null or not bs.has_method("_key_of"):
		return out
	var live: Variant = BeltPath._live
	if not (live is Array):
		return out
	var seen := {}
	var by_key := {}
	for b in live:
		if by_key.size() >= MAX_ITEMS:
			break
		if b == null or not is_instance_valid(b) or not bool(b.get("_door_set")):
			continue
		for m in ["door_stopped", "door_inside"]:
			if not b.has_method(m):
				continue
			var body: Variant = b.call(m)
			if body == null or not is_instance_valid(body) or not (body is RigidBody3D):
				continue
			var id := (body as Object).get_instance_id()
			if seen.has(id):
				continue
			seen[id] = true
			var e := _entry(body as RigidBody3D, bs)
			if not e.is_empty():
				by_key["%s|%s|%09.3f" % [e[0], e[1], float(e[2]) + 1000.0]] = e
	var keys := by_key.keys()
	keys.sort()
	for k in keys:
		out.append(by_key[k])
	return out


func _entry(body: RigidBody3D, bs: Object) -> Array:
	var item: Variant = body.get("item_id")
	if not (item is String) or String(item) == "":
		return []
	var on: Variant = body.get_meta(META_RIDER, null)
	if on == null or not is_instance_valid(on) or not (on is Node):
		return []
	var key := String(bs.call("_key_of", on))
	if key == "":
		return []
	var riders: Variant = (on as Object).get("_riders")
	if not (riders is Array):
		return []
	for r in riders:
		if r != null and r.get("body") == body:
			return [key, String(item), snappedf(float(r.get("s")), 0.001), snappedf(float(r.get("side")), 0.001),
				snappedf(float(r.get("reach")), 0.001), int(body.collision_layer), int(body.get_meta("needle_index", -1))]
	return []


# a guest that came in later: the list it missed
func send_all(pid: int = 0) -> void:
	if mp == null or not mp.is_host:
		return
	if pid > 0:
		mp._rx_door_items.rpc_id(pid, _sent)


# ------------------------------------------------------------------ guest

func on_items(list: Array) -> void:
	if mp == null or mp.is_host:
		return
	applied += 1
	var want := {}
	for e in list:
		if want.size() >= MAX_ITEMS:
			break
		# (F3a) nothing from the network goes into a typed variable unchecked
		if not (e is Array) or (e as Array).size() < 7:
			continue
		var a := e as Array
		if not (a[0] is String) or not (a[1] is String):
			continue
		var ok := true
		for i in [2, 3, 4]:
			if not (a[i] is float or a[i] is int):
				ok = false
		if not ok or not (a[5] is int or a[5] is float) or not (a[6] is int or a[6] is float):
			continue
		# the n-th item of this kind on this belt (the list comes sorted by place): an item that
		# moves on to the door keeps its stand-in, which moves with it
		var base := "%s|%s" % [a[0], a[1]]
		var nth := 0
		while want.has("%s|%d" % [base, nth]):
			nth += 1
		want["%s|%d" % [base, nth]] = a
	for k in _stands.keys():
		if not want.has(k):
			_drop_stand(String(k))
	for k in want:
		if not _stands.has(k):
			_stands[k] = {"e": want[k], "node": null, "rider": null, "belt": null}
		else:
			var st: Dictionary = _stands[k]
			var had: Array = st["e"]
			st["e"] = want[k]
			var r: Variant = st["rider"]
			if r != null and (float(had[2]) != float(want[k][2]) or float(had[3]) != float(want[k][3])):
				r.set("s", float(want[k][2]))
				r.set("ps", float(want[k][2]))
				r.set("side", float(want[k][3]))
	_keep()


# Every stand-in on its belt, at its place, as one of the belt's riders.
func _keep() -> void:
	if _stands.is_empty():
		return
	var bs: Variant = _belts_sync()
	var paths: Variant = bs.get("_paths") if bs != null else null
	if not (paths is Dictionary):
		return
	for k in _stands.keys():
		var st: Dictionary = _stands[k]
		var e: Array = st["e"]
		var belt: Variant = (paths as Dictionary).get(String(e[0]))
		if belt == null or not is_instance_valid(belt) or not (belt as Node).is_inside_tree():
			continue
		var riders: Variant = belt.get("_riders")
		if not (riders is Array):
			continue
		var node: Variant = st["node"]
		if node == null or not is_instance_valid(node):
			node = _make_stand(String(e[1]), int(e[5]), int(e[6]))
			if node == null:
				_stands.erase(k)
				continue
			st["node"] = node
			st["rider"] = null
		var r: Variant = st["rider"]
		if st["belt"] != belt or r == null or not (riders as Array).has(r):
			# the old belt (rebuilt) may still hold it
			var old: Variant = st["belt"]
			if old != null and is_instance_valid(old) and old != belt and r != null:
				var oldr: Variant = old.get("_riders")
				if oldr is Array:
					(oldr as Array).erase(r)
			if r != null:
				stands_back += 1
			r = _rider_for(belt, node as RigidBody3D, e)
			if r == null:
				continue
			(riders as Array).append(r)
			belt.set("_queued_still", false)
			(node as Node).set_meta(META_RIDER, belt)
			st["rider"] = r
			st["belt"] = belt
			stands_put += 1
		# the belt may have let it go once (thawed it): ours stays frozen and still
		var rb := node as RigidBody3D
		if not rb.freeze:
			rb.freeze_mode = RigidBody3D.FREEZE_MODE_STATIC
			rb.freeze = true


func _rider_for(belt: Object, body: RigidBody3D, e: Array) -> Variant:
	if typeof(_rider_cls) == TYPE_BOOL:
		_rider_cls = null
		var scr: Variant = BeltPath
		if scr is Script:
			var c: Variant = (scr as Script).get_script_constant_map().get("Rider")
			if c is Script and (c as Script).can_instantiate():
				_rider_cls = c
		if _rider_cls == null:
			push_warning("[NP] door items: no belt rider class in this game build, off")
	if _rider_cls == null:
		return null
	var r: Variant = (_rider_cls as Script).new()
	if r == null:
		return null
	var s := float(e[2])
	r.set("body", body)
	r.set("reach", float(e[4]))
	r.set("prop", true)
	r.set("seq", -1)
	r.set("s", s)
	r.set("ps", s)
	r.set("side", float(e[3]))
	r.set("rest", Basis())
	r.set("speed", 0.0)
	return r


# A bare body in the tree first, then the item's script: the script's setup (_ready) never runs.
func _make_stand(item: String, layer: int, needle: int) -> RigidBody3D:
	if not ItemDb.has_item(item):
		return null
	if not _scripts.has(item):
		var made: Variant = ItemDb.make(item)
		var scr: Variant = made.get_script() if made != null else null
		var tool: Variant = made.get("tool_id") if made != null else null
		if made != null and is_instance_valid(made):
			(made as Node).free()
		_scripts[item] = [scr, tool]
	var pair: Array = _scripts[item]
	if not (pair[0] is Script):
		return null
	var rb := RigidBody3D.new()
	rb.name = "NPDoorStand"
	rb.freeze_mode = RigidBody3D.FREEZE_MODE_STATIC
	rb.freeze = true
	rb.collision_mask = 0
	rb.visible = false
	rb.process_mode = Node.PROCESS_MODE_DISABLED
	add_child(rb)
	rb.set_script(pair[0])
	if not is_instance_valid(rb):
		return null
	rb.set("item_id", item)
	rb.set("display_name", ItemDb.display_name(item))
	if pair[1] != null:
		rb.set("tool_id", pair[1])
	rb.collision_layer = layer
	rb.collision_mask = 0
	if needle >= 0:
		rb.set_meta("needle_index", needle)
	rb.set_meta("np_door_stand", true)
	stands_made += 1
	return rb


func _drop_stand(k: String) -> void:
	var st: Variant = _stands.get(k)
	_stands.erase(k)
	if not (st is Dictionary):
		return
	var belt: Variant = st.get("belt")
	var r: Variant = st.get("rider")
	if belt != null and is_instance_valid(belt) and r != null:
		var riders: Variant = belt.get("_riders")
		if riders is Array:
			(riders as Array).erase(r)
			belt.set("_queued_still", false)
	var node: Variant = st.get("node")
	if node != null and is_instance_valid(node):
		# without the item's script: its exit code (wad drawer, standing containers) has nothing to do
		(node as Node).set_script(null)
		if is_instance_valid(node):
			(node as Node).queue_free()


# test tools only: every stand-in's belt lets it go, the way a belt rebuilt next to a new building
# does (the belt's own release: off its rider list, thawed); the next check must put it back
func dev_let_go() -> int:
	var n := 0
	for k in _stands:
		var st: Dictionary = _stands[k]
		var belt: Variant = st["belt"]
		var node: Variant = st["node"]
		if belt != null and is_instance_valid(belt) and node != null and is_instance_valid(node) 		and belt.has_method("_release_one"):
			belt.call("_release_one", node)
			n += 1
	return n


func stats() -> Dictionary:
	var out := {"stands": _stands.size(), "made": stands_made, "put": stands_put, "back": stands_back,
		"sends": sends, "applied": applied, "sent_now": _sent.size(), "rider_cls": _rider_cls != null}
	var list: Array = []
	for k in _stands:
		var st: Dictionary = _stands[k]
		list.append([k, st["node"] != null and is_instance_valid(st["node"]), st["rider"] != null])
	out["list"] = list
	return out
