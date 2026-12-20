# 控件编辑、输入与保存结果

### setLookOption

按输入来源设置视角、反向、灵敏度、平滑、加速和反馈

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'setLookOption' --args '{"arg1":"3f5f8109-6ea0-4251-9845-c5d300ec5963","arg2":2,"arg3":"touch","arg4":"invertY","arg5":"true"}')
```

```json
{"type":"object","properties":{"arg1":{"type":"string","description":"当前输入编辑器的草稿引用","maxLength":16384},"arg2":{"type":"integer","description":"当前草稿版本"},"arg3":{"type":"string","description":"输入来源","maxLength":16384,"enum":["physical","touch","external"]},"arg4":{"type":"string","description":"视角选项","maxLength":16384,"enum":["independent","invertY","haptic","sensitivity","smoothing","acceleration"]},"arg5":{"type":"string","description":"百分比或布尔文本","maxLength":16384}},"required":["arg1","arg2","arg3","arg4","arg5"],"additionalProperties":false,"dependentRequired":{"arg2":["arg1"],"arg3":["arg1","arg2"],"arg4":["arg1","arg2","arg3"],"arg5":["arg1","arg2","arg3","arg4"]}}
```

执行返回值

返回 `draftRef` 时，该值等于原请求的 `arg1`（draftRef）。

当请求参数为 `{"draftRef":"3f5f8109-6ea0-4251-9845-c5d300ec5963","draftRevision":2,"source":"touch","field":"invertY","value":"true"}` 时：
- `{"state":"draft","draftRef":"3f5f8109-6ea0-4251-9845-c5d300ec5963","draftRevision":3}`
- `{"state":"needsUser"}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["draft","needsUser","busy","unavailable","unknown","failed"]},"reason":{"type":"string"},"draftRef":{"type":"string","description":"业务标识或保存的文字"},"draftRevision":{"type":"integer","description":"产品读取的计数、修订或位置"},"name":{"type":"string","description":"业务标识或保存的文字"},"touch":{"type":"string","description":"业务标识或保存的文字"},"joystickDeadZone":{"type":"number","description":"控件当前保存或投影的数值"},"haptic":{"type":"boolean","description":"真实状态标志"},"source":{"type":"string","description":"业务标识或保存的文字"},"independent":{"type":"boolean","description":"真实状态标志"},"look":{"type":"string","description":"业务标识或保存的文字"},"actions":{"type":"array","description":"触控动作名称","items":{"type":"string","description":"业务标识或保存的文字"}},"changed":{"type":"boolean","description":"该次动作是否改变了序列化业务草稿"}},"additionalProperties":true,"allOf":[{"if":{"properties":{"state":{"const":"draft"}}},"then":{"required":["draftRef","draftRevision"]}}]}
```

### readWorkbenchOutcome

在返回目录后核对先前布局或输入草稿的人机确认结果；无证据回报未知

执行参数

```text
exec-cli(command: ohos-arkTSScript --skillName 'amcl-launcher' --scriptPath 'scripts/LauncherSkill.ets' --functionName 'readWorkbenchOutcome' --args '{"arg1":"05ce49ef-fa73-4186-870b-293cebbfe27e"}')
```

```json
{"type":"object","properties":{"arg1":{"type":"string","description":"先前打开的独立布局或输入草稿引用","maxLength":16384}},"required":["arg1"],"additionalProperties":false}
```

执行返回值

- `{"state":"ready","name":"已保存的布局","layoutId":"saved-profile","revision":2}`
- `{"state":"cancelled"}`
- `{"state":"busy","reason":"anotherRequest"}`
- `{"state":"unavailable","reason":"launcherNotReady"}`
- `{"state":"unknown","reason":"operationUnconfirmed"}`
- `{"state":"failed","reason":"invalidArguments"}`

```json
{"type":"object","required":["state"],"properties":{"state":{"enum":["ready","cancelled","busy","unavailable","unknown","failed"]},"reason":{"type":"string"},"name":{"type":"string"},"layoutId":{"type":"string"},"revision":{"type":"integer"}},"additionalProperties":true,"allOf":[{"if":{"properties":{"state":{"const":"ready"}}},"then":{"required":["name","layoutId","revision"]}}]}
```
