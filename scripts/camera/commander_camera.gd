class_name CommanderCamera
extends Camera3D
## The commander's eyes. Position comes from the tank (rises as the hatch opens);
## look direction is world-space yaw/pitch from the mouse, so the view stays steady
## while the turret or hull turns.
##
## Hatch open: naked eye, wide pitch range, binoculars on the "binoculars" action.
## Hatch closed: periscope with a narrow FOV and pitch range. It turns toward the
## mouse at most at the periscope's turn speed and is limited relative to the turret.

## Radians per pixel of mouse movement at the naked-eye FOV.
@export var mouse_sensitivity: float = 0.003
## Higher = FOV changes (binoculars, hatch) happen faster.
@export var fov_sharpness: float = 15.0
@export var tank: Tank

## Render layer of the own commander's figure (Tank.set_commander_figure_layer): this
## view doesn't draw it, everyone else's views do.
const OWN_COMMANDER_LAYER: int = 3

var _target_yaw: float = 0.0
var _target_pitch: float = 0.0
var _yaw: float = 0.0
var _pitch: float = 0.0
## Extra pitch, yaw and roll (radians) while the view shakes from a hit (HitReaction).
var shake: Vector3 = Vector3.ZERO
## The tank and its placed_version last seen: a new spawn turns the view to the front.
var _placed_tank: Tank
var _placed_seen: int = -1
## The tank whose commander is moved to OWN_COMMANDER_LAYER.
var _figure_tank: Tank


func _ready() -> void:
	set_cull_mask_value(OWN_COMMANDER_LAYER, false)
	_hide_own_figure()
	if tank != null:
		_yaw = tank.global_rotation.y
		_target_yaw = _yaw
		fov = tank.data.commander_fov_deg
		_update_transform()


func _unhandled_input(event: InputEvent) -> void:
	if not current or Input.mouse_mode != Input.MOUSE_MODE_CAPTURED or tank == null:
		return
	var motion := event as InputEventMouseMotion
	if motion == null:
		return
	# Slower mouse when zoomed in, so aim feels the same on screen.
	var zoom_scale: float = fov / tank.data.commander_fov_deg
	_target_yaw = wrapf(_target_yaw - GameSettings.look(motion.relative).x * mouse_sensitivity * zoom_scale, -PI, PI)
	_target_pitch -= GameSettings.look(motion.relative).y * mouse_sensitivity * zoom_scale


## True when looking from the open hatch (past the halfway point of opening).
func is_hatch_view() -> bool:
	return tank != null and tank.get_hatch_progress() >= 0.5


func is_periscope_view() -> bool:
	return tank != null and not is_hatch_view()


func is_binoculars_active() -> bool:
	return current and is_hatch_view() and Input.is_action_pressed("binoculars")


## Sets where the commander wants to look (world yaw/pitch, radians).
func set_target_view(yaw: float, pitch: float) -> void:
	_target_yaw = wrapf(yaw, -PI, PI)
	_target_pitch = pitch


## Looks to the hull's 12 o'clock, level (at once with the hatch open; the periscope turns
## at its own speed and stays within its arc of the turret).
func face_hull_front() -> void:
	if tank == null:
		return
	var forward: Vector3 = -tank.global_basis.z
	set_target_view(atan2(-forward.x, -forward.z), 0.0)


func get_view_yaw() -> float:
	return _yaw


func get_aim_point() -> Vector3:
	return AimRay.cast(self, tank)


func _process(delta: float) -> void:
	_hide_own_figure()
	if tank == null:
		return
	if tank != _placed_tank or tank.placed_version != _placed_seen:
		_placed_tank = tank
		_placed_seen = tank.placed_version
		var forward: Vector3 = -tank.global_basis.z
		_yaw = atan2(-forward.x, -forward.z)
		_target_yaw = _yaw
		_pitch = 0.0
		_target_pitch = 0.0
	var d: TankData = tank.data
	var target_fov: float
	if is_hatch_view():
		_target_pitch = clampf(_target_pitch,
				deg_to_rad(d.open_pitch_min_deg), deg_to_rad(d.open_pitch_max_deg))
		_yaw = _target_yaw
		_pitch = _target_pitch
		target_fov = d.commander_fov_deg
		if is_binoculars_active():
			target_fov = d.binocular_fov_deg()
	else:
		_target_pitch = clampf(_target_pitch,
				deg_to_rad(d.periscope_pitch_min_deg), deg_to_rad(d.periscope_pitch_max_deg))
		var limit: float = deg_to_rad(d.periscope_yaw_limit_deg)
		if limit < PI:
			var turret_yaw: float = tank.get_turret_global_yaw()
			var relative: float = wrapf(_target_yaw - turret_yaw, -PI, PI)
			_target_yaw = wrapf(turret_yaw + clampf(relative, -limit, limit), -PI, PI)
		var step: float = deg_to_rad(d.periscope_turn_speed_deg) * delta
		var yaw_diff: float = wrapf(_target_yaw - _yaw, -PI, PI)
		_yaw = wrapf(_yaw + clampf(yaw_diff, -step, step), -PI, PI)
		_pitch = move_toward(_pitch, _target_pitch, step)
		target_fov = d.periscope_fov_deg
	fov = lerpf(fov, target_fov, 1.0 - exp(-fov_sharpness * delta))
	_update_transform()


func _update_transform() -> void:
	global_transform = Transform3D(Basis.from_euler(Vector3(_pitch, _yaw, 0.0))
			* Basis.from_euler(shake), tank.get_commander_eye_position_interpolated())


## Only this view's own tank's commander is hidden from it (a new tank: the old one shows
## again, the new one hides).
func _hide_own_figure() -> void:
	if _figure_tank == tank:
		return
	if is_instance_valid(_figure_tank):
		_figure_tank.set_commander_figure_layer(1)
	_figure_tank = tank
	if tank != null:
		tank.set_commander_figure_layer(OWN_COMMANDER_LAYER)
