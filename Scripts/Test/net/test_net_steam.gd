extends TestCase

## Steam 传输层的降级契约。
##
## 本机没有 GodotSteam 插件/Steam 客户端, 所以这里验证的是**没有 Steam 时不能崩**:
##   · is_available() 返回 false 而不是抛错;
##   · listen/connect 返回错误码而非崩溃;
##   · NetTool 自动降级到 ENet。
##
## 真实 Steam P2P 收发需要真机 + AppID, 超出本测试的范围(已在 Readme 标注)。


func test_steam_not_available_degrades_gracefully() -> void:
	# 本机无 Steam: 断言"明确不可用", 而不是"能连"
	var available := SteamNetTransport.is_available()
	if available:
		# 有 Steam 的环境不测降级路径
		assert_true(true, "本机有 Steam, 跳过降级断言")
		return
	assert_false(available, "无 Steam 时应报不可用")

	var t := SteamNetTransport.new()
	assert_eq(t.listen(0, 10), ERR_UNAVAILABLE, "无 Steam 时 listen 应返回 ERR_UNAVAILABLE")
	assert_eq(t.connect_to("76561197960287930", 0), ERR_UNAVAILABLE,
		"无 Steam 时 connect 应返回 ERR_UNAVAILABLE")
	# 发送不应崩溃
	assert_eq(t.send(1, PackedByteArray([1, 2, 3]), 0, true), ERR_UNCONFIGURED,
		"无 Steam 时 send 应返回 ERR_UNCONFIGURED")
	t.poll()
	t.close()
	assert_eq(t.get_status(), MultiplayerPeer.CONNECTION_DISCONNECTED, "关闭后应断开")


func test_steam_id_parsing() -> void:
	# SteamID 解析是纯逻辑, 与 Steam 是否可用无关
	assert_eq(SteamNetTransport._parse_steam_id("76561197960287930"), 76561197960287930,
		"纯数字应能解析")
	assert_eq(SteamNetTransport._parse_steam_id("steam:76561197960287930"), 76561197960287930,
		"steam: 前缀应能解析")
	assert_eq(SteamNetTransport._parse_steam_id("  76561197960287930  "), 76561197960287930,
		"首尾空白应被裁剪")
	assert_eq(SteamNetTransport._parse_steam_id("not-a-number"), 0, "非法输入应返回 0")
	assert_eq(SteamNetTransport._parse_steam_id(""), 0, "空串应返回 0")
	assert_eq(SteamNetTransport._parse_steam_id("steam:"), 0, "只有前缀应返回 0")


func test_nettool_falls_back_to_enet_without_steam() -> void:
	# NetTool 自动选传输: 没有 Steam 就该落到 ENet, 而不是连开局都做不到
	var kind := NetTool._resolve_transport(-1)
	if SteamNetTransport.is_available():
		assert_eq(kind, NetTool.Transport.STEAM, "有 Steam 时应选 Steam")
	else:
		assert_eq(kind, NetTool.Transport.ENET, "无 Steam 时应降级到 ENet")

	# 显式指定必须被尊重
	assert_eq(NetTool._resolve_transport(NetTool.Transport.LOOPBACK), NetTool.Transport.LOOPBACK,
		"显式指定回环应被尊重")
	assert_eq(NetTool._resolve_transport(NetTool.Transport.ENET), NetTool.Transport.ENET,
		"显式指定 ENet 应被尊重")


func test_steam_transport_is_nettransport() -> void:
	# 接口一致性: 换传输不能改变同步层的使用方式
	var t := SteamNetTransport.new()
	assert_true(t is NetTransport, "SteamNetTransport 必须是 NetTransport 子类")
	assert_eq(t.get_local_id(), 1, "服务端初始 id 应为 1")
	assert_eq(t.get_peers().size(), 0, "未连接时 peer 列表应空")
	assert_eq(t.get_rtt_ms(1), -1, "未连接时 RTT 应返回 -1")
