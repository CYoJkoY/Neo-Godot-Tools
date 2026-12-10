extends Node

func run():
	Global.health = Other.health
	Global.get_health(2)
	Disabled.health

func shadow(Global):
	Global.health

func scene_run():
	Scene.health
