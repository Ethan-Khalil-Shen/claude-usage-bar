# 金额回归基准（2026-11-07）

删掉旧的读文件代码之前冻结的一份标准答案：以后改计费（引擎的解析、App 的价格表、合并、后台调用的分摊、按天分）时，用它确认金额没变。
冻结时在这份夹具上，引擎和旧代码的 `--dump-cost` 逐字相同（各跑 3 次，都一样）。

## 里面有什么

- `projects/`：9 个会话（15 个文件），从 2026-11-07 00:52 的会话记录快照里截的，打过码（见下面）：
  - `-fixture-01`：跨 0 点（11-06 21:51 → 11-07 00:40）、一本账（后台调用按这本账两天的回复金额分）、session-owner
  - `-fixture-02`：金额为 0 的账（没覆盖到回复）
  - `-fixture-03`：只有后台调用的账（Haiku $0.0011，没覆盖到回复），同一本账写了两行；后面没有带时间的记录，写入时间按文件的修改时间算
  - `-fixture-04`：一个会话三本账
  - `-fixture-05`：非 Claude 模型（deepseek，含子代理），不计入
  - `-fixture-06`：Haiku 5.5、一小时缓存写入
  - `-fixture-07`：10-26，在 7 天以外（读进来但不算进每天，账本也不列）
  - `-fixture-08`：子代理 5 个、fork 副本 5 条（只截了 00:30–00:34，去掉了账本：截短的会话留着账，差额会全被当成后台调用）
  - `-fixture-09`：`<synthetic>` 回复（只截了 12:36–12:37，去掉了账本）
  - 03、04、05、06 原来分别是 10-26、10-25、10-25、10-31 的，整体往后挪了 10、10、10、5 天（时间和账本的起点一起挪），让它们落进同一个 7 天里。
  - 真实数据里没有网页搜索、fast、`inference_geo` 是 us 的回复，这份夹具也没有。
- `settings.txt`：固定的时刻（`now`）和时区（`timeZone`）。
- `expected-dump-cost.txt`：App 在固定的时刻、固定的时区下，对这份夹具 `--dump-cost` 的输出（标准答案）。
- `expected-billing.txt`：引擎读这份夹具以后，每条回复（`B`）和每本账（`L`）的原始数字（引擎测试的标准答案）。

## 打码

- 原样留着：记录的类型和结构、各种 ID（`uuid`、`message.id`、`requestId`、`requestRef`）、哈希、时间、`usage` 的全部数字、模型名、
  `isSidechain`、账本（`cost-state`）的全部数字、`api-request` 的参数。
- 换成「（已打码）」或去掉：prompt、回复、思考、工具的输入和输出、附件、文件内容、系统提示和工具定义（`api-request-shape`）、
  请求内容（`api-request-blob`）、标题、子代理名字、最后一条 prompt。
- 换成假的：会话 ID（`00000000-0000-4000-8000-0000000000NN`）、子代理 ID、项目文件夹、`cwd`、分支名、`slug`、账号和组织 ID。
- 打码以后搜过：没有真实的会话 ID、`/Users/<用户名>` 路径、邮箱。
- 键名同样打码：`file-history-snapshot` 里 `trackedFileBackups` 的键、`api-request-blob` 工具定义里的属性名都换成了同样字节数的假名字（每行的字节数不变、别的字节一个不变），两份标准答案一字没变。
- 永久检查：引擎测试 `GoldenBillingTests` 的「夹具里没有本机的用户名和真实路径」。每个 `.jsonl` 逐行解析，看每个键和字符串值：含 `/` 的只能是 `fixture` 的路径，会话、账号、组织的 ID 只能是假的，不能有邮箱，工具定义的属性名只能是假名字的样子，非 ASCII 的只能是「（已打码）」这几种标记；所有文件都不能有本机的主目录（斜杠、横杠两种写法）和路径、邮箱样子的本机用户名。它只是兜底：不要往这里加没打码的记录，加了新夹具要照上面的规矩逐类看过，再跑这个测试。

## 谁用、怎么跑

- App 的自检「金额回归基准」：`build.sh` 把这个文件夹编进 App（生成 `.build/GoldenCostData.swift`，不进 git）。自检把夹具写进临时文件夹、
  把文件的修改时间设成固定的时刻，用 App 自己跑 `--dump-cost --projects <夹具> --now <固定的时刻>`（环境变量 `TZ` 设成固定的时区），
  和 `expected-dump-cost.txt` 逐字比较。
- 引擎测试 `TokenEfficiencyCore/Tests/TokenEfficiencyCoreTests/GoldenBillingTests.swift`：直接读这个文件夹，和 `expected-billing.txt` 逐行比较。
- 手动跑（拷一份再改修改时间，不改这里的文件）：

  ```
  W=$(mktemp -d)/projects && cp -pR testdata/golden-cost/projects "$W" && find "$W" -type f -exec env TZ=UTC touch -t 202611070100.00 {} + \
    && TZ=Europe/London <App>/Contents/MacOS/ClaudeUsageBar --dump-cost --projects "$W" --now 2026-11-07T01:00:00Z \
    | diff - testdata/golden-cost/expected-dump-cost.txt && echo 一致
  ```

- 为什么要固定这几样：`--dump-cost` 只算“现在”往前 7 天；按天分看时区；最后一本账后面没有带时间的记录时，写入时间按文件的修改时间算；
  `--now` 时引擎也不做 90 天的清理（清理按真实的日期算，不然过了 90 天夹具就被换成汇总）。

## 什么时候可以改标准答案

只有有意影响金额的改动。先列出全部差异、逐条说明原因，用户确认以后才改：
重新生成 `expected-dump-cost.txt`（照上面手动跑的命令，把输出写进文件）；`GOLDEN_RECORD=1 TokenEfficiencyCore/scripts/test.sh --filter GoldenBillingTests`
重写 `expected-billing.txt`。只是代码重构、金额不该变的，标准答案一个字都不应该变。
