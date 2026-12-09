local _ = require("gettext")

return {
    fullname = _("坏线避让 / Defect Line Guard"),
    description = _([[
让屏幕上的物理坏线（横贯屏幕的细线）永远落在两行文字之间。

v7：页边距在正文**渲染之前**就按标定结果偏移好，正文只排一次版。
打开书之后插件不执行任何动作 —— 没有重排、没有重载、没有
「Styles have changed」弹窗。

坏线位置完全可配置，不绑定任何机型。
仅支持可重排文档（EPUB / MOBI / AZW3 / FB2 / TXT …），不支持 PDF / DJVU / CBZ。
]]),
    version = "7.0.0",
    author = "WorkBuddy",
}
