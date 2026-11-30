class_name Subtitles
extends VBoxContainer
## English subtitles for the Swedish voice calls (SquadRadio plays them all and calls `show_clip`):
## a line low in the middle of the screen, "Speaker: text", while the clip plays and
## `HOLD_AFTER_S` after. Lines in data/ui/subtitles_en.txt, keyed by the clip's file name.
## Off with GameSettings.subtitles (Settings → Sound). The first `HINT_LINES` subtitles of a
## match carry a small note saying so, so nobody is stuck with them.

const LINES_PATH: String = "res://data/ui/subtitles_en.txt"
const HOLD_AFTER_S: float = 0.8
const MIN_SHOW_S: float = 1.6
const HINT_LINES: int = 3
const HINT_TEXT: String = "Subtitles can be turned off: Esc → Settings → Sound"

## Distance from the bottom of the screen (UI px), above SpectateLabel.
@export var bottom_px: float = 120.0
@export var font_size: int = 19
@export var speaker_color: Color = Color(0.86, 0.55, 0.22)

static var _lines: Dictionary = {}   # clip name -> [speaker, text]

var _label: RichTextLabel
var _hint: Label
var _left: float = 0.0
var _hints_shown: int = 0


func _ready() -> void:
	_load_lines()
	set_anchors_preset(Control.PRESET_CENTER_BOTTOM)
	grow_horizontal = Control.GROW_DIRECTION_BOTH
	grow_vertical = Control.GROW_DIRECTION_BEGIN
	offset_left = -380.0
	offset_right = 380.0
	offset_bottom = -bottom_px
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	alignment = BoxContainer.ALIGNMENT_END
	_label = RichTextLabel.new()
	_label.bbcode_enabled = true
	_label.fit_content = true
	_label.scroll_active = false
	_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_label.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_label.add_theme_font_size_override("normal_font_size", font_size)
	_label.add_theme_font_size_override("bold_font_size", font_size)
	_label.add_theme_color_override("default_color", MenuTheme.TEXT)
	_label.add_theme_color_override("font_outline_color", Color(0, 0, 0, 0.9))
	_label.add_theme_constant_override("outline_size", 6)
	add_child(_label)
	_hint = Label.new()
	_hint.text = HINT_TEXT
	_hint.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_hint.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_hint.add_theme_font_size_override("font_size", 12)
	_hint.add_theme_color_override("font_color", MenuTheme.MUTED)
	_hint.add_theme_color_override("font_outline_color", Color(0, 0, 0, 0.9))
	_hint.add_theme_constant_override("outline_size", 4)
	add_child(_hint)
	visible = false


func _process(delta: float) -> void:
	if not visible:
		return
	_left -= delta
	if _left <= 0.0 or not GameSettings.subtitles:
		visible = false


## A clip starts playing: its subtitle (if there is one and subtitles are on).
func show_clip(stream: AudioStream) -> void:
	if stream == null or not GameSettings.subtitles:
		return
	var line: Array = _lines.get(stream.resource_path.get_file().get_basename(), [])
	if line.is_empty():
		return
	var speaker: String = str(line[0])
	var text: String = str(line[1])
	_label.text = ("[color=#%s][b]%s:[/b][/color] %s" % [speaker_color.to_html(false), speaker, text]) \
			if not speaker.is_empty() else text
	_hint.visible = _hints_shown < HINT_LINES
	_hints_shown += 1
	_left = maxf(stream.get_length(), MIN_SHOW_S) + HOLD_AFTER_S
	visible = true


## Reads "[Speaker]" section lines and "clip_name | text" lines; "# " starts a comment.
static func _load_lines() -> void:
	if not _lines.is_empty():
		return
	var f := FileAccess.open(LINES_PATH, FileAccess.READ)
	if f == null:
		push_warning("Subtitles: no %s" % LINES_PATH)
		return
	var speaker: String = ""
	while not f.eof_reached():
		var raw: String = f.get_line().strip_edges()
		if raw.is_empty() or raw.begins_with("#"):
			continue
		if raw.begins_with("[") and raw.ends_with("]"):
			speaker = raw.substr(1, raw.length() - 2)
			continue
		var bar: int = raw.find("|")
		if bar < 0:
			continue
		_lines[raw.left(bar).strip_edges()] = [speaker, raw.substr(bar + 1).strip_edges()]
