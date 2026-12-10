extends Node

var health: int = 10

func get_health(amount: int = 1) -> int:
	return health + amount
