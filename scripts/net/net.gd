class_name NetSession
extends Node
## Network session (autoload "Net"; other scripts use NetSession.instance). Host-authoritative: the host runs the whole game,
## clients send their TankCommand and draw what the host sends. See NetGame for the
## game side, NetReplicator/NetPuppets for snapshots and NetInput for commands.
##
## Wire: ENet with three channels. Raw packets (SceneMultiplayer.send_bytes) for the
## frequent traffic: snapshots host -> client (unreliable, channel 0) and commands
## client -> host (unreliable, channel 1). Everything else is reliable RPCs on this node
## (channel 2), so the node path is the same on every peer.
##
## Command line (after --): --host [--map vidingsjo] [--bots] [--name N]
##                          --join <ip> [--name N]

signal status_changed(text: String)

const PORT: int = 24680
## Port in use: PORT, or --port N on the command line (several hosts on one machine).
var port: int = PORT
const MAX_CLIENTS: int = 39
const CHANNELS: int = 3
const CH_SNAPSHOT: int = 0
const CH_COMMAND: int = 1
const PACKET_SNAPSHOT: int = 1
const PACKET_COMMAND: int = 2
const PACKET_SQUADS: int = 3
const MENU_SCENE: String = "res://scenes/menu/main_menu.tscn"
const DEFAULT_MAP: String = "res://scenes/scenarios/vidingsjo_free.tscn"
## ENet drops a peer it hasn't heard from in this long (ms). Loading a big map (and the
## first frames' shader compiles) can stall a machine for many seconds.
const PEER_TIMEOUT_MIN_MS: int = 30000
const PEER_TIMEOUT_MAX_MS: int = 60000

## The running session (the autoload), for scripts that can't use the autoload name.
static var instance: NetSession

var player_name: String = "Player"
## Host: every connected player's [name, tank config key] (from rpc_hello), kept across
## map changes so the next NetGame knows them.
var known_peers: Dictionary = {}
## The dedicated server (`--dedicated`): no player of its own, votes between matches.
var server: DedicatedServer
## Host: players who said ready while the next map was still loading.
var _pending_ready: Array[int] = []
## Host: lobby choices (peer -> [team, tank key or ""]) that came while the next map was still
## loading; NetGame plays them once it runs (they were lost before: a deploy then did nothing).
var _pending_lobby: Dictionary = {}
var _vote_panel: VotePanel
var _load_gen: int = 0
## Client: when the dedicated server's next-map vote opens (ticks msec), -1 = none due.
var _vote_due_ms: int = -1
var map_path: String = ""
var bots: bool = false
## The running game in the loaded map (null in menus).
var game: NetGame
var status: String = ""

# statistics (bytes of our own packets and RPC payloads, per second)
var in_bps: float = 0.0
var out_bps: float = 0.0
var snapshots_per_s: float = 0.0
var _in_bytes: int = 0
var _out_bytes: int = 0
var _snapshots: int = 0
var _stat_time: float = 0.0
var _stats_label: Label
# frame statistics for the overlay, per second: frames, slowest frame
var fps: float = 0.0
var frame_avg_ms: float = 0.0
var frame_worst_ms: float = 0.0
var _frames: int = 0
var _frame_worst_s: float = 0.0


func _ready() -> void:
	instance = self
	process_mode = Node.PROCESS_MODE_ALWAYS
	_make_stats_overlay()
	GameSettings.apply_all.call_deferred(get_tree())   # once the window is up
	var smp := multiplayer as SceneMultiplayer
	smp.peer_packet.connect(_on_packet)
	multiplayer.peer_connected.connect(_on_peer_connected)
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)
	multiplayer.connected_to_server.connect(_on_connected)
	multiplayer.connection_failed.connect(_on_failed.bind("connection failed"))
	multiplayer.server_disconnected.connect(_on_failed.bind("host left"))
	_parse_command_line.call_deferred()


func _parse_command_line() -> void:
	var args: PackedStringArray = OS.get_cmdline_user_args()
	var map: String = DEFAULT_MAP
	var join_ip: String = ""
	MatchSettings.load_settings()
	if not MatchSettings.player_name.is_empty():
		player_name = MatchSettings.player_name   # --name below still wins
	var do_host: bool = false
	var dedicated: bool = false
	var log_dir: String = ""
	var i: int = 0
	while i < args.size():
		match args[i]:
			"--host": do_host = true
			"--bots": bots = true
			"--map":
				i += 1
				map = _map_from_arg(args[i])
			"--join":
				i += 1
				join_ip = args[i]
			"--name":
				i += 1
				player_name = args[i]
			"--port":
				i += 1
				port = int(args[i])
			"--dedicated": dedicated = true
			"--log-dir":
				i += 1
				log_dir = args[i]
		i += 1
	if dedicated:
		server = DedicatedServer.new()
		server.name = "DedicatedServer"
		if log_dir != "":
			server.log_dir = log_dir
		add_child(server)
		server.start(map if args.has("--map") else "")
	elif do_host:
		host(map, bots)
	elif join_ip != "":
		join(join_ip)


static func _map_from_arg(a: String) -> String:
	if a.begins_with("res://"):
		return a
	for dir: String in ["res://scenes/maps/", "res://scenes/scenarios/"]:
		if ResourceLoader.exists(dir + a + ".tscn"):
			return dir + a + ".tscn"
	return DEFAULT_MAP


# --- Session --------------------------------------------------------------------------

func host(map: String, with_bots: bool) -> Error:
	var peer := ENetMultiplayerPeer.new()
	var err: Error = peer.create_server(port, MAX_CLIENTS, CHANNELS)
	if err != OK:
		_set_status("could not host on port %d (%s)" % [port, error_string(err)])
		return err
	multiplayer.multiplayer_peer = peer
	NetRole.role = NetRole.Role.HOST
	map_path = map
	bots = with_bots
	_set_status("hosting on port %d" % port)
	_load_map(map)
	return OK


## `ip` may carry a port ("host:port", e.g. a playit.gg tunnel); without one `port` is used.
func join(ip: String) -> Error:
	if ip.count(":") == 1:
		var parts: PackedStringArray = ip.split(":")
		if parts[1].is_valid_int():
			ip = parts[0]
			port = int(parts[1])
	var peer := ENetMultiplayerPeer.new()
	var err: Error = peer.create_client(ip, port, CHANNELS)
	if err != OK:
		_set_status("could not connect (%s)" % error_string(err))
		return err
	multiplayer.multiplayer_peer = peer
	NetRole.role = NetRole.Role.CLIENT
	_set_status("connecting to %s ..." % ip)
	return OK


## Back to the menu, closing the connection.
func leave() -> void:
	if multiplayer.multiplayer_peer != null:
		multiplayer.multiplayer_peer.close()
	multiplayer.multiplayer_peer = OfflineMultiplayerPeer.new()
	NetRole.role = NetRole.Role.OFFLINE
	_vote_due_ms = -1
	game = null
	get_tree().change_scene_to_file(MENU_SCENE)


func my_id() -> int:
	return multiplayer.get_unique_id()


## Single player: loads the map like a hosted one and adds the deploy lobby
## (MatchLobby) instead of NetGame.
## Scenarios named <map>_tutorial: offline, no lobby, not in the map list or the server's vote.
const TUTORIAL_TAG: String = "_tutorial"
const TUTORIAL_MAP: String = "res://scenes/scenarios/vidingsjo_tutorial.tscn"


func play_offline(path: String) -> void:
	_load_map(path, true)


## Loads the map on a thread (so the connection keeps being serviced), then adds NetGame
## (offline: MatchLobby).
## Each load gets a number; an older one still waiting gives up when a newer starts
## (a map change during a slow load ran two change_scene and could make two NetGames).
func _load_map(path: String, offline: bool = false) -> void:
	_load_gen += 1
	var gen: int = _load_gen
	_set_status("loading %s ..." % path.get_file().get_basename())
	ResourceLoader.load_threaded_request(path)
	while ResourceLoader.load_threaded_get_status(path) == ResourceLoader.THREAD_LOAD_IN_PROGRESS:
		await get_tree().process_frame
		if gen != _load_gen:
			return
	var packed := ResourceLoader.load_threaded_get(path) as PackedScene
	if packed == null:
		_set_status("could not load %s" % path)
		return
	if gen != _load_gen:
		return
	get_tree().change_scene_to_packed(packed)
	while get_tree().current_scene == null or get_tree().current_scene.scene_file_path != path:
		await get_tree().process_frame
		if gen != _load_gen:
			return
	if offline and path.get_file().get_basename().ends_with(TUTORIAL_TAG):
		return   # the tutorial plays the map's own PlayerRig (TutorialMode)
	if offline:
		var lobby := MatchLobby.new()
		lobby.name = "MatchLobby"
		get_tree().current_scene.add_child(lobby)
		return
	var g := NetGame.new()
	g.name = "NetGame"
	get_tree().current_scene.add_child(g)


func _set_peer_timeout(id: int) -> void:
	var peer := multiplayer.multiplayer_peer as ENetMultiplayerPeer
	var p: ENetPacketPeer = peer.get_peer(id) if peer != null else null
	if p != null:
		p.set_timeout(0, PEER_TIMEOUT_MIN_MS, PEER_TIMEOUT_MAX_MS)


func _on_peer_connected(id: int) -> void:
	if NetRole.is_host():   # clients only have a direct link to the host (id 1)
		_set_peer_timeout(id)
	if NetRole.is_host():
		_set_status("player %d connected" % id)


func _on_peer_disconnected(id: int) -> void:
	if server != null:
		server.on_peer_left(id)
	known_peers.erase(id)
	_pending_ready.erase(id)
	_pending_lobby.erase(id)
	if NetRole.is_host() and game != null:
		game.on_client_left(id)


func _on_connected() -> void:
	_set_peer_timeout(1)
	_set_status("connected, loading map ...")
	var cfg: TankConfig = TankConfigs.get_selected()
	rpc_id(1, "rpc_hello", player_name, cfg.key() if cfg != null else "")


func _on_failed(reason: String) -> void:
	_set_status(reason)
	if NetRole.is_client():
		leave.call_deferred()   # not inside the peer's own signal


func _set_status(text: String) -> void:
	status = text
	print("net: ", text)
	status_changed.emit(text)


# --- Raw packets ------------------------------------------------------------------------

func send_raw(bytes: PackedByteArray, to: int, channel: int) -> void:
	(multiplayer as SceneMultiplayer).send_bytes(bytes, to,
			MultiplayerPeer.TRANSFER_MODE_UNRELIABLE_ORDERED, channel)
	_out_bytes += bytes.size()


func _on_packet(id: int, packet: PackedByteArray) -> void:
	_in_bytes += packet.size()
	if game == null or packet.is_empty():
		return
	var buf := StreamPeerBuffer.new()
	buf.data_array = packet
	var kind: int = buf.get_u8()
	if kind == PACKET_SNAPSHOT and NetRole.is_client() and id == 1:
		_snapshots += 1
		game.on_snapshot(buf)
	elif kind == PACKET_COMMAND and NetRole.is_host():
		game.on_command(id, buf)
	elif kind == PACKET_SQUADS and NetRole.is_client() and id == 1:
		game.on_squads(buf)


# --- RPCs (all reliable; the game logic is in NetGame) --------------------------------

@rpc("any_peer", "call_remote", "reliable", 2)
func rpc_hello(name_: String, config_key: String) -> void:
	if NetRole.is_host():
		known_peers[multiplayer.get_remote_sender_id()] = [name_.strip_edges().left(20), config_key]
		if server != null:
			server.on_hello(multiplayer.get_remote_sender_id())
		rpc_id(multiplayer.get_remote_sender_id(), "rpc_welcome", map_path, bots,
				Weather.current().resource_path)
		if game != null:
			game.on_client_hello(multiplayer.get_remote_sender_id(), name_, config_key)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_welcome(map: String, with_bots: bool, weather_path: String) -> void:
	map_path = map
	bots = with_bots
	Weather.set_by_path(weather_path)   # the host's weather, whatever this menu says
	_load_map(map)


@rpc("any_peer", "call_remote", "reliable", 2)
func rpc_ready() -> void:
	if not NetRole.is_host():
		return
	var peer: int = multiplayer.get_remote_sender_id()
	_pending_lobby.erase(peer)   # choices sent before this were made in the old map's lobby
	if _game_ready():
		game.on_client_ready(peer)
	elif not _pending_ready.has(peer):
		_pending_ready.append(peer)   # the host is still loading the same map


## Host: the NetGame of the map being played is up (not the old map's while the next loads).
func _game_ready() -> bool:
	return game != null and is_instance_valid(game) and game.is_inside_tree() \
			and game.get_parent().scene_file_path == map_path


## Host (NetGame, once the map is up): lobby choices that came while it loaded.
func take_pending_lobby() -> Dictionary:
	var out: Dictionary = _pending_lobby.duplicate()
	_pending_lobby.clear()
	return out


## Host (NetGame, once the map is up): the players who were ready before it.
func take_pending_ready() -> Array[int]:
	var out: Array[int] = _pending_ready.duplicate()
	_pending_ready.clear()
	return out


## Host: every client loads `path` (with this weather) and the host does too; the
## connections stay. Used by the dedicated server between matches.
## Host: `path` is the scene in the tree and its NetGame is running (DedicatedServer's
## LOADING ends here: before, the old map's mode still answered).
func is_map_ready(path: String) -> bool:
	var scene: Node = get_tree().current_scene
	return scene != null and scene.scene_file_path == path and game != null \
			and is_instance_valid(game) and game.is_inside_tree() and game.get_parent() == scene


func change_map(path: String) -> void:
	map_path = path
	_close_vote_panel()
	rpc("rpc_change_map", path, Weather.current().resource_path)
	_load_map(path)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_change_map(path: String, weather_path: String) -> void:
	map_path = path
	Weather.set_by_path(weather_path)
	_close_vote_panel()
	_vote_due_ms = -1
	game = null
	_load_map(path)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_vote_open(labels: Array, seconds: float, counts: Array, current: int) -> void:
	_vote_due_ms = -1
	_close_vote_panel()
	_vote_panel = VotePanel.new()
	get_tree().root.add_child(_vote_panel)
	_vote_panel.open(labels, seconds, counts, current)


## Dedicated server, at a match's end: the vote for the next map opens in `seconds`.
@rpc("authority", "call_remote", "reliable", 2)
func rpc_vote_coming(seconds: float) -> void:
	_vote_due_ms = Time.get_ticks_msec() + roundi(seconds * 1000.0)


## Seconds until the next-map vote opens (shown on the Scoreboard), -1 when none is due.
func vote_seconds_left() -> float:
	if _vote_due_ms < 0:
		return -1.0
	return maxf(0.0, (_vote_due_ms - Time.get_ticks_msec()) / 1000.0)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_vote_state(counts: Array) -> void:
	if is_instance_valid(_vote_panel):
		_vote_panel.set_counts(counts)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_vote_close(winner: String, index: int) -> void:
	if is_instance_valid(_vote_panel):
		_vote_panel.close(winner, index)


@rpc("any_peer", "call_remote", "reliable", 2)
func rpc_vote(index: int) -> void:
	if NetRole.is_host() and server != null:
		server.on_vote(multiplayer.get_remote_sender_id(), index)


func _close_vote_panel() -> void:
	if is_instance_valid(_vote_panel):
		_vote_panel.queue_free()
	_vote_panel = null


@rpc("authority", "call_remote", "reliable", 2)
func rpc_spawn_tank(net_id: int, owner_id: int, team: int, data_path: String, xform: Transform3D) -> void:
	print_verbose("net: rpc_spawn_tank %d (game %s)" % [net_id, game != null])
	if game != null:
		game.on_spawn_tank(net_id, owner_id, team, data_path, xform)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_despawn_tank(net_id: int) -> void:
	if game != null:
		game.on_despawn_tank(net_id)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_shell(net_id: int, shell_index: int, from: Vector3, velocity: Vector3, flash: bool) -> void:
	if game != null:
		game.on_shell(net_id, shell_index, from, velocity, flash)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_shot_result(text: String, outcome: int) -> void:
	if game != null:
		game.on_shot_result(text, outcome)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_kill_feed(entry: Array) -> void:
	if game != null:
		game.on_kill_feed(entry)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_hit_record(data: Array) -> void:
	if game != null:
		game.on_hit_record(data)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_mine_hit() -> void:
	if game != null:
		game.on_mine_hit()


@rpc("authority", "call_remote", "reliable", 2)
func rpc_struck(outcome: int, direction: Vector3) -> void:
	if game != null:
		game.on_struck(outcome, direction)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_mine_laid(id: int, data_path: String, at: Vector3, team: int,
		known_by: PackedInt32Array) -> void:
	if game != null:
		game.on_mine_laid(id, data_path, at, team, known_by)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_mine_known(id: int, team: int) -> void:
	if game != null:
		game.on_mine_known(id, team)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_mine_gone(id: int, exploded: bool) -> void:
	if game != null:
		game.on_mine_gone(id, exploded)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_wreck_moves(keys: PackedVector3Array, poses: Array) -> void:
	if game != null:
		game.on_wreck_moves(keys, poses)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_wreck(spec: String, at: Transform3D, turret_yaw: float, gun_pitch: float) -> void:
	if game != null:
		game.on_wreck(spec, at, turret_yaw, gun_pitch)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_team_spot(key: int, point: Vector3) -> void:
	if game != null:
		game.on_team_spot(key, point)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_tree_felled(field: NodePath, index: int, direction: Vector3) -> void:
	if game != null:
		game.on_tree_felled(field, index, direction)


## Lobby (MatchLobby): client -> host team and tank, host -> clients the roster.
@rpc("any_peer", "call_remote", "reliable", 2)
func rpc_pick_team(team: int) -> void:
	if not NetRole.is_host():
		return
	var peer: int = multiplayer.get_remote_sender_id()
	if _game_ready():
		game.on_pick_team(peer, team)
	else:
		_pending_lobby[peer] = [team, ""]


## The team comes along, so a deploy works even if the team pick was lost.
@rpc("any_peer", "call_remote", "reliable", 2)
func rpc_deploy(config_key: String, team: int) -> void:
	if not NetRole.is_host():
		return
	var peer: int = multiplayer.get_remote_sender_id()
	if _game_ready():
		game.on_deploy(peer, config_key, team)
	else:
		_pending_lobby[peer] = [team, config_key]


@rpc("authority", "call_remote", "reliable", 2)
func rpc_roster(rows: Array) -> void:
	if game != null:
		game.on_roster(rows)


## Client -> host: switch team (0: a bot's or a free place, else ask that player).
@rpc("any_peer", "call_remote", "reliable", 2)
func rpc_team_switch(with_peer: int) -> void:
	if NetRole.is_host() and game != null:
		game.on_team_switch(multiplayer.get_remote_sender_id(), with_peer)


## Client -> host: the answer to `from_peer`'s team swap request.
@rpc("any_peer", "call_remote", "reliable", 2)
func rpc_swap_answer(from_peer: int, accept: bool) -> void:
	if NetRole.is_host() and game != null:
		game.on_swap_answer(multiplayer.get_remote_sender_id(), from_peer, accept)


## Client -> host: the player picked another tank (TankConfig key).
@rpc("any_peer", "call_remote", "reliable", 2)
func rpc_change_tank(config_key: String, tank_name: String) -> void:
	if NetRole.is_host() and game != null:
		game.on_change_tank(multiplayer.get_remote_sender_id(), config_key, tank_name)


## Host -> client: players of the other team to ask for a swap: [[peer, name], ...].
@rpc("authority", "call_remote", "reliable", 2)
func rpc_team_choices(choices: Array) -> void:
	if game != null:
		game.on_team_choices(choices)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_swap_offer(from_peer: int, from_name: String) -> void:
	if game != null:
		game.on_swap_offer(from_peer, from_name)


## Host -> client: a short line on screen (MatchNotice).
@rpc("authority", "call_remote", "reliable", 2)
func rpc_notice(text: String, seconds: float) -> void:
	if game != null:
		game.on_notice(text, seconds)


## Client -> host: a one-shot tank action (RemoteController.ACTION_*: smoke, abandon).
@rpc("any_peer", "call_remote", "reliable", 2)
func rpc_tank_action(kind: int) -> void:
	if NetRole.is_host() and game != null:
		game.on_tank_action(multiplayer.get_remote_sender_id(), kind)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_turret_toss(net_id: int, velocity: Vector3, spin: Vector3) -> void:
	if game != null:
		game.on_turret_toss(net_id, velocity, spin)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_tank_smoke(net_id: int, points: PackedVector3Array) -> void:
	if game != null:
		game.on_tank_smoke(net_id, points)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_optics_dirt(amount: float) -> void:
	if game != null:
		game.on_optics_dirt(amount)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_near_miss(direction: Vector3) -> void:
	if game != null:
		game.on_near_miss(direction)


@rpc("any_peer", "call_remote", "reliable", 2)
func rpc_squad_order(kind: int, target: Vector3) -> void:
	if NetRole.is_host() and game != null:
		game.on_squad_order(multiplayer.get_remote_sender_id(), kind, target)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_squad_radio(net_id: int, kind: int, at: Vector3) -> void:
	if game != null:
		game.on_squad_radio(net_id, kind, at)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_squad_down(net_id: int, index: int, screamed: bool) -> void:
	if game != null:
		game.on_squad_down(net_id, index, screamed)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_squad_smoke(net_id: int, at: Vector3) -> void:
	if game != null:
		game.on_squad_smoke(net_id, at)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_squad_aim(net_id: int, index: int, point: Vector3) -> void:
	if game != null:
		game.on_squad_aim(net_id, index, point)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_squad_shot(net_id: int, kind: int, from: Vector3, velocity: Vector3) -> void:
	if game != null:
		game.on_squad_shot(net_id, kind, from, velocity)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_koth_state(state: Dictionary) -> void:
	if game != null:
		game.on_koth_state(state)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_free_state(state: Dictionary) -> void:
	if game != null:
		game.on_free_state(state)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_thunder_state(state: Dictionary) -> void:
	if game != null:
		game.on_thunder_state(state)


@rpc("authority", "call_remote", "reliable", 2)
func rpc_koth_bonus(team: int, points: float, shooter_id: int) -> void:
	if game != null:
		game.on_koth_bonus(team, points, shooter_id)


## Counts an RPC's payload for the statistics (approximate: arguments only).
func count_out(bytes: int) -> void:
	_out_bytes += bytes


# --- Statistics overlay (F3): frame rate, renderer, network ---------------------------

func _make_stats_overlay() -> void:
	var layer := CanvasLayer.new()
	layer.layer = 100
	add_child(layer)
	_stats_label = Label.new()
	_stats_label.position = Vector2(12.0, 12.0)
	_stats_label.add_theme_font_size_override("font_size", 16)
	_stats_label.add_theme_constant_override("outline_size", 5)
	_stats_label.add_theme_color_override("font_outline_color", Color(0.0, 0.0, 0.0, 0.9))
	_stats_label.visible = false
	layer.add_child(_stats_label)


func _unhandled_input(event: InputEvent) -> void:
	if event.is_action_pressed("net_stats"):
		_stats_label.visible = not _stats_label.visible


func _process(delta: float) -> void:
	_stat_time += delta
	_frames += 1
	_frame_worst_s = maxf(_frame_worst_s, delta)
	if _stat_time >= 1.0:
		in_bps = _in_bytes / _stat_time
		out_bps = _out_bytes / _stat_time
		snapshots_per_s = _snapshots / _stat_time
		fps = _frames / _stat_time
		frame_avg_ms = _stat_time * 1000.0 / _frames
		frame_worst_ms = _frame_worst_s * 1000.0
		_in_bytes = 0
		_out_bytes = 0
		_snapshots = 0
		_frames = 0
		_frame_worst_s = 0.0
		_stat_time = 0.0
	if _stats_label.visible:
		_stats_label.text = _stats_text()


func _stats_text() -> String:
	var lines: PackedStringArray = _perf_lines()
	var role: String = ["offline", "host", "client"][NetRole.role]
	lines.append("NET %s  id %d  peers %d" % [role, my_id() if NetRole.is_online() else 0,
			multiplayer.get_peers().size() if NetRole.is_online() else 0])
	lines.append("in %.1f kB/s  out %.1f kB/s" % [in_bps / 1024.0, out_bps / 1024.0])
	if NetRole.is_client():
		lines.append("snapshots %.0f/s  ping %d ms" % [snapshots_per_s, ping_ms()])
	if game != null:
		lines.append("tanks %d" % game.tanks.size())
	lines.append(status)
	return "\n".join(lines)


## FPS and frame times over the last second, then what the renderer drew last frame.
func _perf_lines() -> PackedStringArray:
	var draw_calls: int = int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME))
	var objects: int = int(Performance.get_monitor(Performance.RENDER_TOTAL_OBJECTS_IN_FRAME))
	var prims: float = Performance.get_monitor(Performance.RENDER_TOTAL_PRIMITIVES_IN_FRAME)
	var vram: float = Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED)
	var vsync: String = "on" if DisplayServer.window_get_vsync_mode() != DisplayServer.VSYNC_DISABLED else "off"
	return PackedStringArray([
		"FPS %.0f  frame %.1f ms  worst %.1f ms  (vsync %s)" % [fps, frame_avg_ms, frame_worst_ms, vsync],
		"draw calls %d  objects %d  triangles %.0fk  VRAM %.0f MB" % [draw_calls, objects, prims / 1000.0,
				vram / 1048576.0],
		"",
	])


## Round-trip time to the host in ms (client), 0 if unknown.
func ping_ms() -> int:
	var peer := multiplayer.multiplayer_peer as ENetMultiplayerPeer
	if peer == null or not NetRole.is_client():
		return 0
	var host_peer: ENetPacketPeer = peer.get_peer(1)
	return int(host_peer.get_statistic(ENetPacketPeer.PEER_ROUND_TRIP_TIME)) if host_peer != null else 0
