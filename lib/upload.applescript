-- 百度网盘上传值守。只向调用方返回固定枚举，不返回窗口内容。
-- 纯分类函数的测试输入来自合成文本。只认可可解释的上传状态。
on classifyView(windowLabel, statusLabels, buttonLabels)
    set hasActivity to false
    set hasFinish to false
    set hasPause to false
    set hasBlocker to false
    set hasOtherTask to false
    set failureCount to 0
    set buttonCount to 0
    set isUploadList to (windowLabel is in {"上传列表", "上传任务"})
    repeat with entryText in statusLabels
        set labelText to contents of entryText
        if labelText is "上传失败" then
            set failureCount to failureCount + 1
        else if labelText contains "失败" or labelText contains "错误" or labelText contains "网络异常" then
            set hasBlocker to true
        else if labelText contains "暂停" or labelText contains "等待" or labelText contains "排队" then
            set hasPause to true
        else if labelText starts with "正在上传" or labelText starts with "上传中" then
            set hasActivity to true
        else if labelText starts with "上传速度" and labelText contains "/s" then
            set hasActivity to true
        else if labelText is in {"全部上传完成", "上传全部完成", "上传任务已全部完成"} then
            set hasFinish to true
        else if isUploadList and labelText is "全部完成" then
            set hasFinish to true
        else if labelText contains "/s" or labelText contains "下载中" or labelText contains "正在下载" or labelText contains "传输中" then
            set hasOtherTask to true
        end if
    end repeat
    repeat with itemLabel in buttonLabels
        set labelText to contents of itemLabel
        if labelText is "重新上传" then
            set buttonCount to buttonCount + 1
        else if labelText is "继续上传" or labelText is "恢复上传" then
            set hasPause to true
        else if labelText contains "重试" or labelText contains "重新上传" then
            set hasBlocker to true
        else if labelText is "暂停上传" or labelText is "取消上传" then
            set hasOtherTask to true
        end if
    end repeat
    if hasBlocker then return "failed"
    if hasPause then return "paused"
    if failureCount > 0 or buttonCount > 0 then
        if failureCount is 1 and buttonCount is 1 and not hasOtherTask and not hasActivity and not hasFinish then return "retryable"
        return "failed"
    end if
    if hasActivity then return "active"
    if hasOtherTask then return "unknown"
    if hasFinish then return "complete"
    return "unknown"
end classifyView

-- 原生适配器。只在明确的失败任务行中允许一次操作。
on verifyRow(retryControl)
    tell application "System Events"
        set rowNode to retryControl
        repeat 5 times
            set rowNode to value of attribute "AXParent" of rowNode
            set nodeRole to role of rowNode
            if nodeRole is "AXRow" then exit repeat
            if nodeRole is not in {"AXCell", "AXGroup"} then return false
        end repeat
        if (role of rowNode) is not "AXRow" then return false
        set rowItems to entire contents of rowNode
        if (count of rowItems) > 100 then return false
        set failures to 0
        set actionsFound to 0
        repeat with rowElement in rowItems
            set rowRole to role of rowElement
            if rowRole is "AXStaticText" then
                if (value of rowElement) is "上传失败" then set failures to failures + 1
            else if rowRole is "AXButton" then
                if (name of rowElement) is "重新上传" then set actionsFound to actionsFound + 1
            end if
        end repeat
        return (failures is 1 and actionsFound is 1)
    end tell
end verifyRow

on run argv
    if (count of argv) is not 1 then return "error"
    set scanMode to item 1 of argv
    if scanMode is not in {"read", "retry"} then return "error"
    try
        with timeout of 12 seconds
            tell application "System Events"
                if not UI elements enabled then return "denied"
                set matchesFound to every application process whose name is "百度网盘" or name is "BaiduNetdisk"
                if (count of matchesFound) is 0 then return "lost"
                if (count of matchesFound) is not 1 then return "ambiguous"
                set targetProcess to item 1 of matchesFound
                if not (visible of targetProcess) then return "window"
                set windowMatches to 0
                set openedWindows to windows of targetProcess
                repeat with currentWindow in openedWindows
                    set currentLabel to name of currentWindow
                    if currentLabel is in {"上传列表", "上传任务", "传输列表", "传输"} then
                        set windowMatches to windowMatches + 1
                        set targetWindow to contents of currentWindow
                        set windowLabel to currentLabel
                    end if
                end repeat
                if windowMatches is 0 then return "window"
                if windowMatches is not 1 then return "ambiguous"
                if (value of attribute "AXMinimized" of targetWindow) is not false then return "window"
                if (count of sheets of targetWindow) > 0 then return "ambiguous"
                set allItems to entire contents of targetWindow
                if (count of allItems) is 0 or (count of allItems) > 1500 then return "partial"
                set statusLabels to {}
                set buttonLabels to {}
                set retryIndex to 0
                repeat with itemIndex from 1 to count of allItems
                    set currentItem to item itemIndex of allItems
                    set currentRole to role of currentItem
                    if currentRole is "AXStaticText" then
                        set currentValue to value of currentItem
                        if currentValue is missing value then return "partial"
                        set end of statusLabels to currentValue as text
                    else if currentRole is "AXButton" then
                        set buttonLabel to name of currentItem
                        if buttonLabel is missing value then return "partial"
                        if buttonLabel is "重新上传" then
                            if (enabled of currentItem) is not true then return "failed"
                            set retryIndex to itemIndex
                        end if
                        if (enabled of currentItem) is true then set end of buttonLabels to buttonLabel as text
                    end if
                end repeat
                set signalValue to my classifyView(windowLabel, statusLabels, buttonLabels)
                if signalValue is not "retryable" then return signalValue
                if retryIndex is 0 then return "failed"
                set retryControl to item retryIndex of allItems
                if not (my verifyRow(retryControl)) then return "failed"
                if scanMode is "read" then return "retryable"

                -- 申请重试时已重新读取全窗。只允许前台、主窗口中的精确按钮。
                if scanMode is not "retry" then return "error"
                if (frontmost of targetProcess) is not true then return "changed"
                if (value of attribute "AXMain" of targetWindow) is not true then return "changed"
                if (name of targetWindow) is not windowLabel then return "changed"
                if (role of retryControl) is not "AXButton" then return "changed"
                if (name of retryControl) is not "重新上传" then return "changed"
                if (enabled of retryControl) is not true then return "changed"
                if (count of sheets of targetWindow) > 0 then return "changed"
                perform action "AXPress" of retryControl
                return "requested"
            end tell
        end timeout
    on error number errCode
        if errCode is in {-1743, -25211, -10004} then return "denied"
        if errCode is in {-600, -609} then return "lost"
        return "error"
    end try
end run
