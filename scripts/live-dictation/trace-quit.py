"""Temporarily instrument the installed app in explicitly diagnostic builds."""

from pathlib import Path
import sys


source = Path(sys.argv[1])
text = source.read_text()
replacements = {
    "        QuitRequest.dismissBlockingUI()\n":
        '        vlog("QUIT TRACE received quit Apple event")\n'
        "        QuitRequest.dismissBlockingUI()\n"
        '        vlog("QUIT TRACE dismissed blocking UI")\n',
    "        DispatchQueue.main.async { NSApp.terminate(nil) }\n":
        "        DispatchQueue.main.async {\n"
        '            vlog("QUIT TRACE invoking NSApplication.terminate")\n'
        "            NSApp.terminate(nil)\n"
        '            vlog("QUIT TRACE returned from NSApplication.terminate")\n'
        "        }\n",
    "    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {\n":
        "    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {\n"
        '        vlog("QUIT TRACE delegate received request; busy=\\(activationController?.audioRecorder.hasTakeInFlight ?? false)")\n',
    "        waitForTakeToFinish { NSApp.reply(toApplicationShouldTerminate: true) }\n":
        "        waitForTakeToFinish {\n"
        '            vlog("QUIT TRACE replying yes to AppKit")\n'
        "            NSApp.reply(toApplicationShouldTerminate: true)\n"
        "        }\n",
    "        func poll() {\n":
        "        var firstPoll = true\n"
        "        func poll() {\n"
        "            if firstPoll {\n"
        "                firstPoll = false\n"
        '                vlog("QUIT TRACE first quit poll")\n'
        "            }\n",
    "    func applicationWillTerminate(_ notification: Notification) {\n":
        "    func applicationWillTerminate(_ notification: Notification) {\n"
        '        vlog("QUIT TRACE applicationWillTerminate")\n',
}
for old, new in replacements.items():
    if text.count(old) != 1:
        sys.exit(f"Could not place quit trace: expected one {old.strip()!r}")
    text = text.replace(old, new)
source.write_text(text)
