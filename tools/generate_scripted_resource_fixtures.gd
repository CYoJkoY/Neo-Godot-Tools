extends SceneTree

func _init():
	var generation = Engine.get_version_info().major
	var success = save_and_verify(generation, "scripted_style", "style_marker")
	success = save_and_verify(generation, "embedded_style", "embedded_marker") and success
	quit(0 if success else 1)

func save_and_verify(generation, fixture, marker):
	var base_path = "res://resources/" + fixture + str(generation)
	var style = load(base_path + ".tres")
	if style == null or style.get(marker) != 42:
		push_error("Could not load scripted fixture: " + base_path + ".tres")
		return false
	var save_error
	if generation >= 4:
		save_error = ResourceSaver.call("save", style, base_path + ".res", 32)
	else:
		save_error = ResourceSaver.call("save", base_path + ".res", style, 32)
	var saved = ResourceLoader.load(base_path + ".res", "StyleBoxFlat", 0 if generation >= 4 else true)
	if save_error != OK or saved == null or saved.get(marker) != 42:
		push_error("Could not round-trip scripted fixture: " + base_path + ".res")
		return false
	print("Verified scripted resource: " + base_path + ".res")
	return true
