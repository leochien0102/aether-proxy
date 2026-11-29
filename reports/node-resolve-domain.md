# NODE_RESOLVE 事件地址与节点 ID 错配修复

工作目录：`/workspace/openwrt/aether-resolve-review`。

## Diff 摘要

- `aether-proxy/src/lib/apply.uc`：`resolve_node()` 与 `resolve_node_failed()` 的 FALLBACK / FAILED 共四处事件删除 `node: address`，保留 `domain`、`lkg_ip`；不改日志等级、重试、DNS/LKG 选择与返回结果。
- `luci-app-aether-proxy/htdocs/luci-static/resources/aether-proxy/model/logs.js`：两条模板只描述域名本次解析失败及使用 LKG / 无 LKG 的结果，不再引用节点 ID，不承诺后续恢复。
- `luci-app-aether-proxy/po/zh_Hans/aether-proxy.po`：同步替换两条英文原文与中文翻译。
- `docs/09-logging.md`：同步参数契约，注明历史 `node` 实际为地址，新旧事件均按 domain 展示；原始 args 不改写。
- `tests/unit/apply.uc`：扩展既有最终结果测试，覆盖两条后端路径的四个结果，断言精确 args（不含 node）、等级、事件数量和 LKG 返回结果；显式失败路径不另发解析命令。
- `tests/luci/logs.test.js`：覆盖 H28K 历史参数及新参数，FALLBACK / FAILED，中英文，有/无名称表及地址键碰撞；通过现有真实页面控制器 + DOM doubles 检查文案、等级样式、原始 args；检查其他节点事件仍按 ID 展示。

H28K 输入：`{node:'gallant-jpe.aetherhub.cc',domain:'gallant-jpe.aetherhub.cc',lkg_ip:'20.243.152.198'}`。
预期中文：`无法解析 gallant-jpe.aetherhub.cc，使用最近可用地址 20.243.152.198`。

## 验证状态与待执行命令

本会话只有 read/edit/write 工具，没有 shell/exec 或浏览器工具。以下命令均**未执行**，无退出码或实际测试输出，不能视为通过：

```sh
cd /workspace/openwrt/aether-resolve-review
tests/host/ucode tests/run.uc
node --test --test-timeout=30000 tests/luci/logs.test.js tests/luci/logs-names.test.js tests/luci/overview.test.js tests/luci/overview-switch.test.js
bash tests/luci/run.sh
bash tests/daemon/run.sh
bash tests/monitor/run.sh
bash tests/reload/run.sh
bash tests/review.sh
git diff --check
git diff --stat
git diff -- aether-proxy/src/lib/apply.uc luci-app-aether-proxy/htdocs/luci-static/resources/aether-proxy/model/logs.js luci-app-aether-proxy/po/zh_Hans/aether-proxy.po docs/09-logging.md tests/unit/apply.uc tests/luci/logs.test.js
```

已静态阅读后端解析实现、日志事件目录、LuCI 日志模型及页面控制器、相关后端与前端测试及测试入口。无全仓搜索工具，未完成全仓调用方/夹具扫描。新增前端测试调用仓库实际视图控制器，但使用已有 DOM doubles，不等同于真实 LuCI 浏览器验证。

`tests/review.sh` 用 `<base>...HEAD` 检查已提交 diff；本次未提交，执行时需另审工作区 diff。

## 审查退回修订（301/302/317/319/320/321/322）

- 已完整阅读并修改 `tests/luci/logs-names.test.js`。原先两条 NODE_RESOLVE fixture 错把 `node` 当有效 ID，导致名称、catalog coverage、原始 args、legacy 和页面/概览预期连带失效。
- 将两条解析事件移出名称查表 `CASES`，catalog coverage 的严格集合相等断言不变；其余节点和订阅事件的名称、label、删除引用、缺参、原型键保护、原始 args、失败刷新与 legacy 覆盖均保留。
- 添加独立解析事件回归：新参数、H28K 地址形状的历史参数、旧 synthetic ID/label 参数；有/无 names 和域名键碰撞；文案、原始 args、筛选及失败刷新均按 domain 检查。无 names 不再要求两条解析事件保留旧的节点前缀。
- 页面安全名称与重新筛选改用 `NODE_STALE` 保留原覆盖；另保留历史解析事件，确认筛选后显示域名而非节点名称。
- 概览原因改为 domain 预期，覆盖无 node 的新事件、node 为地址的历史事件、旧 synthetic ID、label 及删除引用；概览目标/当前节点仍显示原有名称。
- 另外完整阅读 `aether-proxy/model/overview.js`、`tests/luci/overview.test.js` 和 `tests/luci/overview-switch.test.js`。概览的两个失败原因分支均复用 `logs.message()`，无需改生产逻辑；`overview.test.js` 中 `switchEvents()` 与 `SWITCH_REASON_CASES` 两处 synthetic NODE_RESOLVE fixture 更新为 `{ domain, lkg_ip: '' }`。旧参数兼容仍由独立历史用例覆盖。
- 本轮只有上述两个测试文件和本报告新增修改；没有继续改生产逻辑，也没有删除其余节点事件的断言。
- 本轮仍无 shell/exec 或浏览器工具：上述定向命令、全套 LuCI 命令及 diff 检查**未执行**，不能声称 7 项失败已实测通过。旧模板消费者仅完成上述已知文件静态检查，尚不能替代全仓搜索。

## 边界与风险

- 未推送、未合并 main、未操作设备或共享 feed；所有写入仅在分配工作树中。
- 未改 DNS/LKG、日志等级或其他事件模板；不迁移或重写历史事件文件。
- 旧版已安装 LuCI 仍使用旧模板；本修复针对更新后的 LuCI 读取新旧事件，前后端应配套更新。
- `TODO(design)`：无新增。

## Lead 独立复审

初审发现既有 LuCI 名称及概览用例仍要求按节点显示，退回同一 CLI agent 修订。复用已构建的宿主 ucode 后，`bash tests/luci/run.sh` 1208 通过、0 失败，含历史事件页面控制器回放。`tests/host/ucode tests/run.uc` 成功；`CI_TOOLS_DIR=/workspace/openwrt/ci-spike/tools bash tests/review.sh` 为 0 FAIL、1 WARN（同步日志字段契约必须修改 docs/09-logging.md，设计负责人复核接受）；unit 1798、CLI 225 通过。`git diff --check` 通过。额外 daemon 集成运行超出调用时限，未取得结论，串行排在其后的 monitor/reload 未取得结果。未做真实 Chromium/LuCI 点击验证，未改设备或发布。
