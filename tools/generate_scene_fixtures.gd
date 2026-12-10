extends SceneTree

func internalize_scenes(scene, visited):
	if visited.has(scene):
		return
	visited.append(scene)
	var bundle = scene.get("_bundled")
	for value in bundle.get("variants", []):
		if value is PackedScene:
			internalize_scenes(value, visited)
			value.set_path("")

func _init():
	var generation = Engine.get_version_info().major
	var folder = "res://"
	var scene = load(folder + "main.tscn")
	if scene == null:
		quit(1)
		return
	var output = folder + "godot" + str(generation)
	var plain_error
	var compressed_error
	var bundled_error
	var bundled_compressed_error
	if generation >= 4:
		plain_error = ResourceSaver.call("save", scene, output + ".scn", 0)
		compressed_error = ResourceSaver.call("save", scene, output + "_compressed.scn", 32)
	else:
		plain_error = ResourceSaver.call("save", output + ".scn", scene, 0)
		compressed_error = ResourceSaver.call("save", output + "_compressed.scn", scene, 32)
	internalize_scenes(scene, [])
	if generation >= 4:
		bundled_error = ResourceSaver.call("save", scene, output + "_bundled.scn", 0)
		bundled_compressed_error = ResourceSaver.call("save", scene, output + "_bundled_compressed.scn", 32)
	else:
		bundled_error = ResourceSaver.call("save", output + "_bundled.scn", scene, 0)
		bundled_compressed_error = ResourceSaver.call("save", output + "_bundled_compressed.scn", scene, 32)
	print("Scene fixture generation: ", Engine.get_version_info(), " plain=", plain_error, " compressed=", compressed_error)
	print("Bundled fixtures: plain=", bundled_error, " compressed=", bundled_compressed_error)
	quit(0 if plain_error == OK and compressed_error == OK and bundled_error == OK and bundled_compressed_error == OK else 1)
