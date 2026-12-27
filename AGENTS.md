# AGENTS.md — 项目开发指引

探索的时光（Adventuring Time）：纯本地足迹地图 Flutter 应用，记录一个人的长期地点、行程、路径与人生轨迹线。数据全本地（GPX + JSON），无云服务。

## 开发环境

- **Flutter SDK**：3.44.8 stable，位于 `D:\flutter`（新终端需 `$env:Path += ';D:\flutter\bin'`）；Dart 3.12.2 随自带，`dart` 命令同目录
- **Android 工具链**：SDK 位于 `D:\Android\sdk`（36.0.0），`flutter doctor` Android 绿灯；Java 23 已装；adb 在 `D:\Android\sdk\platform-tools\adb.exe`
- **真机**：开发者选项"USB 安装"不可用 → 用 adb push + 手机文件管理器手动安装 APK
- **VS Build Tools 2022**：17.14.37，路径 `C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools`；已装组件：MSVC C++ 工具集、CMake、Windows 10 SDK（19041），`flutter doctor` Windows 检查全绿
- **网络（墙内）**：瓦片源清单与可用性见 README「瓦片源」；搜索/反地理编码用 Photon，Nominatim 墙内不可用，勿切换验证

### 已知坑：VS workload 标记

微软 17.14 通道清单（vsman）缺失 `NativeDesktop`/`VCTools` workload 定义，导致 VS 安装器无法安装这两个 workload，`flutter doctor` 曾报 "Visual Studio is missing necessary components"。

已解决方式：手动补写实例的 `state.packages.json`，加入两个 Workload 条目（`C:\ProgramData\Microsoft\VisualStudio\Packages\_Instances\<实例id>\state.packages.json`）。

**不要用 `setup.exe modify` 重装/改动组件**——它重写该文件会冲掉手动标记；若被冲掉，重跑补丁脚本 `%USERPROFILE%\AppData\Local\Temp\opencode\fix_vs_state.ps1`（需管理员）。

### 已知坑：gradle Kotlin 增量缓存冲突

插件模块 Kotlin 编译任务并发写同一增量缓存报 `Could not close incremental caches ... Storage is already registered`，已通过 `android/gradle.properties` 中 `org.gradle.parallel=false` + `kotlin.incremental=false` 解决；若仍报错，先杀残留 java 进程（gradle/kotlin daemon）再构建。

### MCP

- **Dart/Flutter 官方 MCP**（`dart mcp-server`）：已配置在全局 `%USERPROFILE%\.config\opencode\opencode.jsonc`（注意扩展名是 jsonc，不是 json）；功能：启动应用、查看 widget 树、截图、热重载等，通过连接运行中的 Flutter 应用的 VM Service 工作
- 浏览器调试：chrome-devtools MCP（对 Flutter 桌面应用不适用，仅网页）

## 验证与发布（调用 devtool 子代理）

测试、编译 Windows/APK、推到手机、commit、推 GitHub 一律调用 `devtool` 子代理（`.opencode/agent/devtool.md`），主 agent 只给步骤名（test / build-windows / build-apk / push-phone / commit / push-gh）与 commit message，不自己执行这些命令。流程细节与版本号规则见该文件，主 agent 注意两点：

- **commit message 由主 agent 完整给出**，原样提交，不追加"测试全绿"之类冗余说明
- **build-apk 由 devtool 自增版本号，主 agent 点名时不要预先改 `pubspec.yaml`/`lib/version.dart`**，否则重复自增跳号

## 启动应用（避免卡死/重复进程占用）

**不要用 `Start-Process flutter.bat` 或直接 `flutter run` 起后台**：opencode 终端会等待整个进程树结束（flutter 工具派生 dart/app 子进程后仍不返回），表现为命令看似没执行完。**改用 WScript.Shell.Run 让 Flutter 进程脱离进程树监控（成为"孤儿"），脚本返回后外部工具不再阻塞**：

```powershell
# 先杀残留进程（旧实例占用 exe 会导致构建/运行失败；重复实例也会互相干扰）
Get-Process -Name "adventuring_time" -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Seconds 2
$ws = New-Object -ComObject WScript.Shell
$cmd = 'cmd /c "D:\flutter\bin\flutter.bat run -d windows > %USERPROFILE%\AppData\Local\Temp\opencode\flutter_run.log 2> %USERPROFILE%\AppData\Local\Temp\opencode\flutter_run_err.log"'
$ws.Run($cmd, 0, $false)   # 0=隐藏窗口, false=不等待
# 轮询进程出现（约 30-90s），再 sleep 十几秒等数据/瓦片就绪；从日志 grep "VM Service" 拿调试地址
```

- `Start-Process` 直接跑 flutter.bat 会阻塞：flutter 进程树（flutter→dart→app）挂在 Start-Process 派生的子进程下，外部终端一直等待整棵树结束
- 退出后统一 `Get-Process adventuring_time | Stop-Process -Force` 清理，避免下次启动时旧实例占用

## 架构（lib/）

| 文件 | 职责 |
|---|---|
| `models.dart` | Person/Trip/Waypoint/PathData/TrackPoint/GpxFile/TripBundle；`isEvent=true`=长期地点 |
| `gpx_io.dart` | GPX 解析/序列化（atrip 扩展字段：isEvent、timePrecision、起终点引用、orderIds） |
| `storage.dart` | 磁盘读写：people/life/trips/media/backups；写前自动备份（内容无变化时跳过，手动备份 force 始终生成） |
| `sync.dart` | 同步单元/清单构建/打包落盘/合并逻辑（`mergePerson`）；`SyncRemote` 抽象（HTTP 或本地目录） |
| `sync_server.dart` | Windows 端内置 HTTP 同步服务器（默认端口 8024，只做文件读写） |
| `ai_server.dart` | Windows 本机 AI 行程录入接口（127.0.0.1，默认端口 8025）：HTTP 路由/校验、草稿解析、应用级服务控制器 `aiServerProvider`、瓦片预览与保存回调 |
| `ai_map.dart` | 地图预览投影纯函数（经纬度↔像素、瓦片范围）、用 `dart:ui` 拼接瓦片并叠加中心十字/经纬网/署名 |
| `transfer.dart` | 人物整包 `.atrip` 导入导出、备份导出、Android 写入下载目录 |
| `version.dart` | `appVersion`（设置页「关于」显示） |
| `providers.dart` | Riverpod：personDataProvider（单人全量数据 PersonData）、写操作统一在此（先落盘再更新 state）；含 `reorderTripItem` 行程内按天调序 |
| `lifecycle.dart` | 纯函数：haversine、buildLifePath（轨迹线）、tripStats、formatLatLng、defaultGpsTrackName/splitGpsPath（轨迹命名与切分） |
| `geo_search.dart` | Photon 搜索 searchAddress / 反向 reverseAddress |
| `tile_cache.dart` | 瓦片磁盘缓存 |
| `location_service.dart` | 安卓定位通道封装 + `recordingProvider`（RecordingNotifier 记录会话，恢复/停止，无暂停）；Windows 不 watch |
| `views/map_page.dart` | 地图主页面（核心，改动最多）；安卓含蓝点、记录浮层（左上按钮/右上信息条/右下回位）、实时轨迹层；按设置叠加经纬度网格 |
| `views/latlon_grid.dart` | 经纬度网格图层（`LatLonGridLayer`，步长随缩放自适应 + 度数标注；`gridStepDeg`/`gridLabel` 纯函数可测） |
| `views/dialogs.dart` | 全部表单对话框（地点/路径/行程/人）；`pickValueDialog` 年/月选择器；`showRecordSaveDialog` 轨迹保存 |
| `views/timeline_page.dart` | 时间线（长期地点+行程混合，`buildTimelineItems` 纯函数可测） |
| `views/trip_detail_page.dart` | 行程详情（说明内联编辑、按日期分组、组内手动调序 orderIds；统计含记录里程+推算里程） |
| `views/person_shell.dart` | 主壳（Tab 地图/时间线/统计） |
| `views/map_actions.dart` | 跨页地图动作通道（`mapPageActionProvider`：定位坐标、打开图层面板、在地图上选中地点/路径/行程） |
| `views/stats_page.dart` / `settings_page.dart` / `widgets.dart` | 统计 / 设置（瓦片源即时生效、清除瓦片缓存、瓦片缓存自动更新开关、经纬度网格开关、本机 AI 接口开关/端口、数据目录）/ 公共组件（`pickImageBytes` 分平台） |
| `docs/AI-API.md` | 本机 AI 接口契约与 AI 操作流程说明 |
| `driver_main.dart` | MCP 测试入口（见下） |

## 数据模型要点

- **长期地点**：`Waypoint.isEvent=true`，存 life.gpx，必填到达时间（time+timePrecision 年/月/日），参与时间线/轨迹线
- **普通地点**：必须归属某行程（对话框下拉必选），存 trip.gpx
- **路径**：GPS 轨迹（trk，点带 time），仅由安卓实时记录产生，不可手绘
- **行程内手动调序**：`GpxFile.orderIds`（路径/地点 id 混合，仅行程内）；空 = 按时间排序，覆盖全部项时按自定义顺序展示
- **行程起终点**：Trip.startEventId/endEventId 引用长期地点
- **id 唯一性**：`newId()` 由时间戳 + 进程内递增序号 + 随机数组成（同一时刻连续调用不重复）；`parseGpx` 读入时对同一文件内重复/缺失的地点与路径 id 自动分配唯一 id，兼容旧版批量创建产生的重复 id 存档
- 数据根目录：`%USERPROFILE%\AdventuringTime\data\people\<personId>\`

## 关键业务流程

- **地图点击命中** `map_page.dart _openAt`：点击位置与可见地点/路径/连接线做屏幕像素距离检测。**地点/长期地点最高优先**（以图标中心为圆心，阈值 20px；图标中心位于实际位置上方 15px），其次路径（阈值 10px，打开路径卡片），再次行程连接线（打开行程卡片）。不依赖 hover，勿改回 hitNotifier 方案
- **跳转地图** `views/map_actions.dart`：详情页/地点与路径弹窗发 `locateWaypoint/locatePath/locateTrip`（只带类型+id），壳收到后切到地图 tab；地图页从当前数据解析对象、显式打开其图层（行程勾选/长期地点开关），复用 `_selectWaypoint/_selectPath/_selectTrip` 出弹卡高亮，地点 `move` 到 16 级，路径/行程用 `CameraFit.coordinates` 缩放到完整可见（底部留弹卡高度、再退半级；跨 180° 经线按最近等价经度展开）
- **轨迹线** `buildLifePath`：长期地点+行程按时间排序；行程内部路径/地点/起点长期地点按时间相连、**最后连回终点**；段带 `tripId` 供点击打开行程。改它必跑 `test/lifecycle_test.dart`
- **添加地点**：地图落点 → 对话框（名称可异步反向地理编码、到达时间必填、长期地点或选所属行程）。从行程卡片"添加地点"进入时预选行程并预填时间（行程开始或最后地点/路径时间）
- **切分轨迹**：GPS 轨迹（点数 ≥4）路径卡片「切分轨迹」→ 切分模式点轨迹附近吸附最近采样点（两侧各需 ≥2 点）→ 确认框预览前后两段名称/长度/速度 → 确认。前段留原轨迹（说明/照片/起终点引用不变，仅截点；默认时间名按新结束时间重生成），后段为新轨迹（名称按新起始时间用录制同款格式生成、沿用原说明、无照片），同行程；`splitTripPath` 一次落盘并维护 orderIds。核心纯函数 `splitGpsPath` / `defaultGpsTrackName` 在 lifecycle.dart
- **本机 AI 录入行程**（`ai_server.dart` / `ai_map.dart`，详见 PLAN.md §9 与 `docs/AI-API.md`）：Windows 设置页开启后仅监听 `127.0.0.1`（默认 8025，跨启动保留，应用根 `main.dart` 自动恢复）；外部 AI 流程为搜索大致范围（当前 Photon/Nominatim）→ `GET /api/ai/map` 读图 → `POST /api/ai/map/pick` 像素换算 WGS-84 → 更高 zoom 确认 → `POST /api/ai/trips` 提交坐标。保存统一走 `PersonDataNotifier.createTripWithPlaces`（单次 `_commit`），写请求串行；只新建行程+普通地点，可引用该人物已有长期地点作起/终点（`GET /api/ai/events` 列出，校验 `isEvent=true`），不直接改存档文件、不接新搜索/地图服务、不创建路径/长期地点/媒体。地图预览复用 `tile_cache.dart` 的模板展开与缓存加载，AI 找不到标注时问用户不猜坐标
- **安卓定位记录**（Kotlin 前台服务 + 地图页浮层，详见 PLAN.md §7）：左上开始/停止、右上信息条（时长/里程/实时速度）、橙色实时轨迹层、蓝点、右下回位。核心不变量：无暂停、一整段，计时=当前-会话开始（大退/被杀也算）；服务仅"记录中"运行（前台 1s / 后台 5s），采样（>20m 或 >20s）与落盘在原生侧，被杀 `START_STICKY` 按 startMs 恢复；前台每次定位都推实时位置给蓝点。GPS 轨迹保存后展示平均/最高速度（口径见 `pathSpeedStats`，超 21s 间隔段不计）。Windows 上相关 UI 走 `Platform.isAndroid` 分支且不 watch `recordingProvider`

## 测试与验证

- 单元/组件测试：`test/`（gpx_io/lifecycle/storage/sync/widget/ai_map/ai_api）；**提交前测试全绿（由 devtool 的 test 步骤执行）**
- **MCP 驱动测试**：`flutter run -d windows -t lib/driver_main.dart` 提供自定义 handler（addWaypoint/addPath/getData/focusMap/reverse/uiState 等），配合 `dart_dtd connect` + `dart_flutter_driver_command`。**Windows 上 driver tap 地图/按钮不可靠**，多用于对话框流程与数据验证
- **Windows 窗口验证**：driver 无法 hover/拖拽；确认渲染/点击效果用 Win32 模拟真实鼠标点击（SetCursorPos+mouse_event，注意后台窗口首次点击只激活），或截屏后用 describe-image 查看
- 开发功能时的窗口验证仅在用户明确要求自行测试时进行，否则只写代码，编译好让用户测试

## 约定与陷阱

- 回复与注释用中文，无 emoji（全局 AGENTS.md 已约定）
- **文档需及时更新**：功能/数据模型/命令/测试数等有实质变化时，同步更新 README.md、PLAN.md、AGENTS.md 与涉及的功能说明，随提交一起进版本，不留欠账
- 不写无意义代码；对外部输入做必要校验；基础依赖不可用直接抛错
- `analysis_options.yaml` 用 flutter_lints 6；勿引入新的状态管理/地图方案
- 修改 models/gpx_io 时同步检查 `test/gpx_io_test.dart` 与 `storage_test.dart`
- 地图图层筛选（_LayerToggles）是内存态：全部（= 长期地点 + 全选行程）、长期地点开关、按行程勾选；行程相关连接线（含首尾长期地点连接）随行程勾选显示，连接线按行程着色，长期地点间直线灰色，默认全开
- **GitHub 推送**：本机直连 github.com 不通。git push 失败就停下来，请用户开梯子后重试——不要自己配置代理或连代理
- **release APK 必须显式声明 INTERNET 权限**（main AndroidManifest.xml）：Flutter 只在 debug/profile 构建自动注入，release 缺了会瓦片/搜索全部失败（踩过坑）
- 瓦片源在设置页保存后即时生效（invalidate tileUrlProvider）；设置页有"清除瓦片缓存"按钮（删应用数据/tiles 目录并清空 Flutter ImageCache、通知 TileLayer 重载）
- 瓦片缓存按 z/x/y 平铺，同目录 `.src` 记录来源模板；「瓦片缓存自动更新」开关（`tileCacheOverwriteProvider`，默认关）开启时，地图 build 把值同步到 `DiskCachedTileProvider.overwriteMismatched`，异源瓦片浏览到时重下覆盖，下载失败回退旧缓存
- 瓦片无数据区域（部分源高等级无数据）当前直接显示灰块；低 zoom 放大兜底已论证未实施（见 PLAN.md §8）
