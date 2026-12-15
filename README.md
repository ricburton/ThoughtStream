# ThoughtStream

**[Download ThoughtStream for Mac](https://github.com/ricburton/ThoughtStream/releases/latest/download/ThoughtStream.dmg)**

ThoughtStream allows you talk to all the popular models side-by-side. It is open source, native Swift source code. You can also talk to local models that are on your Mac.

I made this for myself. If you find it useful, and want to change something, feel free to mould it to your needs.

See [API-key connections](API-Keys.md) for provider accounts and authenticated
model servers, and [TestFlight releases](Scripts/TestFlight.md) for the iOS
upload and distribution workflow in the current source.

## Run a command on another computer

1. On the Mac, open **File → Remote Computers…** (⇧⌘R), or search for **SSH** in the Command Bar.
2. Choose an SSH alias or enter `user@host`. Leave **Port** blank to use your SSH settings. Click **Connect**.
3. Set **Remote folder** if needed. Enter a command such as `pwd` and press **⌘Return**. Return alone adds a line. Each run starts a fresh `/bin/sh` on the same connection.

To review a command from a chat, select the text and choose **Session → Use Selection as Remote Command…**. Only **Run** executes it. **Add to Chat** appends selected output or the whole log to the focused draft for review. You decide when to send it.

ThoughtStream uses macOS OpenSSH, a verified host key and noninteractive authentication such as an SSH key or agent. For a new host, verify its fingerprint in Terminal first. The other computer needs a Unix shell and SSH terminal support. You can type aliases from included SSH config files even when they aren't listed in **Choose**.

**Stop** (⌘.) sends Control-C. If the connection drops, check the other computer before repeating work. Background processes may continue. **Choose → Clear Recent Computers** clears saved addresses and ports. Closing the window clears its command and log. Avoid putting secrets in command lines, which can appear in process lists.

[![Side-by-side conversations](screenshots/conversations.png)](screenshots/conversations.png)

[![Activity logs](screenshots/activity-logs.png)](screenshots/activity-logs.png)
