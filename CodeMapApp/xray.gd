extends Control
## X-ray: planes laid out by depth, with your latest steps drawn between them.
const BOX := Vector2(220, 54)
var spots := {}
var steps: Array = []  # [from, to, label]
var here := ""

func show_data(data: Dictionary, names: Array, depth: Dictionary) -> void:
	spots.clear()
	var rows := {}
	for p in names:
		var d: int = depth.get(p, 0)
		var col: int = rows.get(d, 0)
		rows[d] = col + 1
		spots[p] = Vector2(30 + col * 300 + d * 40, 20 + d * 130)
	steps.clear()
	for r in data.get("route", []):
		var a: Dictionary = data.arrows.get(r.id, {})
		if not a.is_empty() and a.to != "" and spots.has(a.from) and spots.has(a.to):
			steps.append([a.from, a.to, a.get("label", r.id)])
	steps = steps.slice(-8)
	here = str(data.plane)
	var most := Vector2(400, 300)
	for s in spots.values():
		most = most.max(s + BOX + Vector2(60, 40))
	custom_minimum_size = most
	queue_redraw()

func _draw() -> void:
	var font := get_theme_default_font()
	for p in spots:
		var rect := Rect2(spots[p], BOX)
		draw_rect(rect, Color("20242f"))
		draw_rect(rect, Color("ffd24a") if p == here else Color("4a5270"), false, 3.0)
		draw_string(font, spots[p] + Vector2(10, 33), str(p), HORIZONTAL_ALIGNMENT_LEFT, BOX.x - 20, 18)
	for i in steps.size():
		var from: Vector2 = spots[steps[i][0]]
		var to: Vector2 = spots[steps[i][1]]
		var down := to.y >= from.y
		var side := Vector2(20 + i * 22, 0)  # spread lines so repeats stay readable
		var a := from + side + Vector2(0, BOX.y if down else 0.0)
		var b := to + side + Vector2(0, 0.0 if down else BOX.y)
		var color := Color.from_hsv(0.13, 0.8, 1.0, 0.35 + 0.65 * (i + 1) / steps.size())
		draw_line(a, b, color, 3.0, true)
		var dir := (b - a).normalized()
		draw_colored_polygon([b, b - dir.rotated(0.4) * 14, b - dir.rotated(-0.4) * 14], color)
		var mid := a.lerp(b, 0.5)
		draw_circle(mid, 11, color)
		draw_string(font, mid + Vector2(-4, 5), str(i + 1), HORIZONTAL_ALIGNMENT_LEFT, -1, 13, Color.BLACK)
		draw_string(font, Vector2(from.x + BOX.x + 10, from.y + 16 + i * 15), "%d. %s" % [i + 1, steps[i][2]], HORIZONTAL_ALIGNMENT_LEFT, -1, 12, color)
