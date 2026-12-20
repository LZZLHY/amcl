# 官方披风与布局清单

### previewPlayerCape

在真实预览层展示所选披风

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'previewPlayerCape' --args '{"arg1":"appearanceRef","arg2":"capeId"}')
```

```json
{"type":"object","properties":{"arg1":{"type":"string","description":"当前在线外观详情回读的引用","maxLength":16384},"arg2":{"type":"string","description":"拥有的披风 ID；空串为无披风","maxLength":16384}},"required":["arg1","arg2"],"additionalProperties":false,"dependentRequired":{"arg2":["arg1"]}}
```

执行返回值

- `{"state":"needsUser","surface":"capePreview"}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["needsUser","busy","unavailable","unknown","failed"]},"reason":{"type":"string"},"surface":{"type":"string"}},"additionalProperties":true,"allOf":[{"if":{"properties":{"state":{"const":"needsUser"}}},"then":{"required":["surface"]}}]}
```

### changePlayerCape

由用户确认穿戴或脱下当前正版账号的披风，并回读远端和本地提交结果

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'changePlayerCape' --args '{"arg1":"appearanceRef","arg2":"capeId"}')
```

```json
{"type":"object","properties":{"arg1":{"type":"string","description":"当前在线外观详情回读的引用","maxLength":16384},"arg2":{"type":"string","description":"拥有的披风 ID；空串为无披风","maxLength":16384}},"required":["arg1","arg2"],"additionalProperties":false,"dependentRequired":{"arg2":["arg1"]}}
```

执行返回值

- `{"state":"ready"}`
- `{"state":"cancelled"}`
- `{"state":"needsUser","reason":"awaitingUser","method":"changePlayerCape","operationRef":"current-operation"}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["ready","cancelled","needsUser","busy","unavailable","unknown","failed"]},"reason":{"type":"string"},"method":{"type":"string"},"operationRef":{"type":"string","minLength":1}},"additionalProperties":true,"allOf":[{"if":{"required":["reason"],"properties":{"reason":{"const":"awaitingUser"}}},"then":{"properties":{"state":{"const":"needsUser"},"method":{"const":"changePlayerCape"}},"required":["operationRef","method"]}}]}
```

### openMinecraftProfileSite

在支持的渠道打开官方资料网站交给用户管理

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'openMinecraftProfileSite' --args '{"arg1":"appearanceRef"}')
```

```json
{"type":"object","properties":{"arg1":{"type":"string","description":"当前在线外观详情回读的引用","maxLength":16384}},"required":["arg1"],"additionalProperties":false}
```

执行返回值

- `{"state":"needsUser"}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["needsUser","busy","unavailable","unknown","failed"]},"reason":{"type":"string"}},"additionalProperties":true}
```

### listControlLayouts

读取完整布局目录、预设、活动方案及加载告警

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'listControlLayouts' --args '{}')
```

```json
{"type":"object","properties":{"arg1":{"anyOf":[{"type":"integer"},{"const":""}],"description":"非负分页起点"}},"required":[],"additionalProperties":false}
```

执行返回值

- `{"state":"ready","items":[],"total":1}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["ready","busy","unavailable","unknown","failed"]},"reason":{"type":"string"},"total":{"type":"integer","description":"产品读取的计数、修订或位置"},"items":{"type":"array","description":"已加载的方案","items":{"type":"object","description":"布局","properties":{"id":{"type":"string","description":"业务标识或保存的文字"},"name":{"type":"string","description":"业务标识或保存的文字"},"revision":{"type":"integer","description":"产品读取的计数、修订或位置"},"preset":{"type":"boolean","description":"真实状态标志"},"active":{"type":"boolean","description":"真实状态标志"},"controls":{"type":"integer","description":"产品读取的计数、修订或位置"}},"additionalProperties":false,"required":["id","name","revision","preset","active","controls"]}},"hasWarnings":{"type":"boolean","description":"真实状态标志"},"deletionState":{"type":"string"},"deletionId":{"type":"string"},"lastImport":{"type":"object","description":"由已授权文件导入返回的本次结果"}},"additionalProperties":true,"allOf":[{"if":{"properties":{"state":{"const":"ready"}}},"then":{"required":["items","total"]}}]}
```

### importControlLayout

通过系统文档选择器和真实兼容性确认导入布局

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'importControlLayout' --args '{}')
```

```json
{"type":"object","properties":{},"required":[],"additionalProperties":false}
```

执行返回值

- `{"state":"ready","id":"id","name":"name","revision":1}`
- `{"state":"cancelled"}`
- `{"state":"needsUser","reason":"awaitingUser","method":"importControlLayout","operationRef":"current-operation"}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["ready","cancelled","needsUser","busy","unavailable","unknown","failed"]},"reason":{"type":"string"},"name":{"type":"string","description":"业务标识或保存的文字"},"id":{"type":"string","description":"业务标识或保存的文字"},"revision":{"type":"integer","description":"产品读取的计数、修订或位置"},"method":{"type":"string"},"operationRef":{"type":"string","minLength":1}},"additionalProperties":true,"allOf":[{"if":{"properties":{"state":{"const":"ready"}}},"then":{"required":["id","name","revision"]}},{"if":{"required":["reason"],"properties":{"reason":{"const":"awaitingUser"}}},"then":{"properties":{"state":{"const":"needsUser"},"method":{"const":"importControlLayout"}},"required":["operationRef","method"]}}]}
```

### useControlLayout

使用指定 ID 和修订的完整操控方案 ready 表示已核对当前活动布局 ID；可用 listControlLayouts 查看该布局。

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'useControlLayout' --args '{"arg1":"name","arg2":"layoutId","arg3":1}')
```

```json
{"type":"object","properties":{"arg1":{"type":"string","description":"方案名称","maxLength":16384},"arg2":{"type":"string","description":"目录返回的方案 ID","maxLength":16384},"arg3":{"type":"integer","description":"目录返回的修订"}},"required":["arg1","arg2","arg3"],"additionalProperties":false,"dependentRequired":{"arg2":["arg1"],"arg3":["arg1","arg2"]}}
```

执行返回值

- `{"state":"ready"}`
- `{"state":"needsUser"}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["ready","needsUser","busy","unavailable","unknown","failed"]},"reason":{"type":"string"}},"additionalProperties":true}
```

### copyControlLayout

复制已核实的原布局，返回独立的新 ID、修订 1 和实际名称。目标名在 trim 后无冲突时保留，重名时依次分配「 副本」「 副本 2」等后缀（完整名称最多 256 UTF-8 字节）。

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'copyControlLayout' --args '{"arg1":"原布局","arg2":"layout-original","arg3":3,"arg4":" 我的布局 "}')
```

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'copyControlLayout' --args '{"arg1":"原布局","arg2":"layout-original","arg3":3,"arg4":" 原布局 "}')
```

```json
{"type":"object","properties":{"arg1":{"type":"string","description":"方案名称","maxLength":16384},"arg2":{"type":"string","description":"目录返回的方案 ID","maxLength":16384},"arg3":{"type":"integer","description":"目录返回的修订"},"arg4":{"type":"string","description":"期望新名称，一至四十字","maxLength":16384}},"required":["arg1","arg2","arg3","arg4"],"additionalProperties":false,"dependentRequired":{"arg2":["arg1"],"arg3":["arg1","arg2"],"arg4":["arg1","arg2","arg3"]}}
```

执行返回值

- `{"state":"ready","id":"copied-layout","name":"我的布局","revision":1}`
- `{"state":"needsUser"}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`
当请求参数为 `{"name":"原布局","layoutId":"layout-original","revision":3,"newName":" 原布局 "}` 时：
- `{"id":"new-copy-layout","name":"原布局 副本 2","revision":1,"state":"ready"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["ready","needsUser","busy","unavailable","unknown","failed"]},"reason":{"type":"string"},"name":{"type":"string","description":"业务标识或保存的文字"},"id":{"type":"string","description":"业务标识或保存的文字","minLength":1},"revision":{"type":"integer","description":"产品读取的计数、修订或位置","const":1}},"additionalProperties":true,"allOf":[{"if":{"properties":{"state":{"const":"ready"}}},"then":{"required":["id","name","revision"]}}]}
```

### renameControlLayout

重命名已存在的非预设方案

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'renameControlLayout' --args '{"arg1":"原布局","arg2":"layout-original","arg3":3,"arg4":" 我的布局 "}')
```

```json
{"type":"object","properties":{"arg1":{"type":"string","description":"方案名称","maxLength":16384},"arg2":{"type":"string","description":"目录返回的方案 ID","maxLength":16384},"arg3":{"type":"integer","description":"目录返回的修订"},"arg4":{"type":"string","description":"新名称，一至四十字","maxLength":16384}},"required":["arg1","arg2","arg3","arg4"],"additionalProperties":false,"dependentRequired":{"arg2":["arg1"],"arg3":["arg1","arg2"],"arg4":["arg1","arg2","arg3"]}}
```

执行返回值

返回 `id` 时，该值等于原请求的 `arg2`（layoutId）。

返回 `name` 时取原请求 `arg4`（newName）去除首尾空白后的值。

当请求参数为 `{"name":"原布局","layoutId":"layout-original","revision":3,"newName":" 我的布局 "}` 时：
- `{"state":"ready","id":"layout-original","name":"我的布局","revision":4}`
- `{"state":"needsUser"}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["ready","needsUser","busy","unavailable","unknown","failed"]},"reason":{"type":"string"},"name":{"type":"string","description":"业务标识或保存的文字"},"id":{"type":"string","description":"业务标识或保存的文字"},"revision":{"type":"integer","description":"产品读取的计数、修订或位置"}},"additionalProperties":true,"allOf":[{"if":{"properties":{"state":{"const":"ready"}}},"then":{"required":["id","name","revision"]}}]}
```

### requestRemoveControlLayout

在应用请求二次确认删除指定自建方案

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'requestRemoveControlLayout' --args '{"arg1":"name","arg2":"layoutId","arg3":1}')
```

```json
{"type":"object","properties":{"arg1":{"type":"string","description":"方案名称","maxLength":16384},"arg2":{"type":"string","description":"目录返回的方案 ID","maxLength":16384},"arg3":{"type":"integer","description":"目录返回的修订"}},"required":["arg1","arg2","arg3"],"additionalProperties":false,"dependentRequired":{"arg2":["arg1"],"arg3":["arg1","arg2"]}}
```

执行返回值

返回 `id` 时，该值等于原请求的 `arg2`（layoutId）。

- `{"state":"needsUser"}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["needsUser","busy","unavailable","unknown","failed"]},"reason":{"type":"string"},"id":{"type":"string","description":"业务标识或保存的文字"}},"additionalProperties":true}
```

### exportControlLayout

通过系统保存指定最新或兼容布局副本

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'exportControlLayout' --args '{"arg1":"name","arg2":"layoutId","arg3":1}')
```

```json
{"type":"object","properties":{"arg1":{"type":"string","description":"方案名称","maxLength":16384},"arg2":{"type":"string","description":"目录返回的方案 ID","maxLength":16384},"arg3":{"type":"integer","description":"目录返回的修订"},"arg4":{"anyOf":[{"type":"boolean"},{"const":""}],"description":"是否导出兼容副本"}},"required":["arg1","arg2","arg3"],"additionalProperties":false,"dependentRequired":{"arg2":["arg1"],"arg3":["arg1","arg2"],"arg4":["arg1","arg2","arg3"]}}
```

执行返回值

- `{"state":"ready","saved":false}`
- `{"state":"cancelled"}`
- `{"state":"needsUser","reason":"awaitingUser","method":"exportControlLayout","operationRef":"current-operation"}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["ready","cancelled","needsUser","busy","unavailable","unknown","failed"]},"reason":{"type":"string"},"saved":{"type":"boolean","description":"真实状态标志"},"method":{"type":"string"},"operationRef":{"type":"string","minLength":1}},"additionalProperties":true,"allOf":[{"if":{"properties":{"state":{"const":"ready"}}},"then":{"required":["saved"]}},{"if":{"required":["reason"],"properties":{"reason":{"const":"awaitingUser"}}},"then":{"properties":{"state":{"const":"needsUser"},"method":{"const":"exportControlLayout"}},"required":["operationRef","method"]}}]}
```

### shareControlLayout

将指定布局交给系统分享面板

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'shareControlLayout' --args '{"arg1":"name","arg2":"layoutId","arg3":1}')
```

```json
{"type":"object","properties":{"arg1":{"type":"string","description":"方案名称","maxLength":16384},"arg2":{"type":"string","description":"目录返回的方案 ID","maxLength":16384},"arg3":{"type":"integer","description":"目录返回的修订"}},"required":["arg1","arg2","arg3"],"additionalProperties":false,"dependentRequired":{"arg2":["arg1"],"arg3":["arg1","arg2"]}}
```

执行返回值

- `{"state":"needsUser","reason":"awaitingUser","method":"shareControlLayout","operationRef":"current-operation"}`
- `{"state":"needsUser","surface":"systemShare"}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["needsUser","busy","unavailable","unknown","failed"]},"reason":{"type":"string"},"surface":{"type":"string"},"method":{"type":"string"},"operationRef":{"type":"string","minLength":1}},"additionalProperties":true,"allOf":[{"if":{"properties":{"state":{"const":"needsUser"}},"not":{"required":["reason"],"properties":{"reason":{"const":"awaitingUser"}}}},"then":{"required":["surface"]}},{"if":{"required":["reason"],"properties":{"reason":{"const":"awaitingUser"}}},"then":{"properties":{"state":{"const":"needsUser"},"method":{"const":"shareControlLayout"}},"required":["operationRef","method"]}}]}
```

### openLayoutWorkbench

打开指定布局的几何编辑或手感与输入编辑器

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'openLayoutWorkbench' --args '{"arg1":"name","arg2":"layoutId","arg3":1,"arg4":"geometry"}')
```

```json
{"type":"object","properties":{"arg1":{"type":"string","description":"方案名称","maxLength":16384},"arg2":{"type":"string","description":"目录返回的方案 ID","maxLength":16384},"arg3":{"type":"integer","description":"目录返回的修订"},"arg4":{"type":"string","description":"编辑分区","maxLength":16384,"enum":["geometry","input"]}},"required":["arg1","arg2","arg3","arg4"],"additionalProperties":false,"dependentRequired":{"arg2":["arg1"],"arg3":["arg1","arg2"],"arg4":["arg1","arg2","arg3"]}}
```

执行返回值

返回 `name` 时，该值等于原请求的 `arg1`（name）。

- `{"state":"needsUser"}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["needsUser","busy","unavailable","unknown","failed"]},"reason":{"type":"string"},"name":{"type":"string","description":"业务标识或保存的文字"}},"additionalProperties":true}
```
