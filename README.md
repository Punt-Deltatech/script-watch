# Script Watch for Roblox Studio

Edit your Roblox game's scripts as files on your PC.

Not made by or affiliated with Roblox. **Windows only.** Free and open source (MIT).

## 3 steps

1. [Download the zip](https://github.com/Punt-Deltatech/script-watch/releases/latest). Right-click it, choose **Extract All**,
   open the new folder and double-click **Start Script Watch**. Keep the black window open.
2. In Roblox Studio, open your game. On the **Plugins** tab, click **Script Watch**.
3. Press **Start**.

Your scripts appear as files. Edit them with any editor. Changes go both ways.

![The Script Watch window while syncing](assets/syncing.png)

There is nothing else to install. It uses Windows PowerShell, which your PC already has.

- If Studio was open in step 1, close it and open it again.
- Your game must be saved to Roblox first.
- Studio may ask you to allow Script Watch to reach `localhost` and to change scripts. Allow both.
- Windows may warn you about a downloaded file. Click **Run**, or **More info** then **Run anyway**.
  Do this only if you got the zip from the official project page.

## Where are my files?

In the `Games` folder, next to **Start Script Watch**. Each game has its own folder with its name.
You can also press **Open folder** in the Script Watch window.

Inside are folders with the same names as in Studio, such as `ServerScriptService`.

| File | In Studio |
| --- | --- |
| `Name.luau` | ModuleScript |
| `Name.server.luau` | Script, RunContext Server |
| `Name.client.luau` | Script, RunContext Client |
| `Name.local.luau` | LocalScript |
| `Name.legacy.luau` | Script, RunContext Legacy (a new Script in Studio is this one) |

A script with scripts inside it is a folder. Its own code is in `init.luau` (or `init.server.luau` and so on).

## What if both changed?

The window shows: **Studio and your files are different. Which do you want to keep?**

- **Keep Studio**: your file is changed to match Studio.
- **Keep my file**: Studio is changed to match your file.
- With two or more scripts, there are also buttons for all of them. Press those twice.

The one you do not keep is saved as a backup first.

![The window asking which side to keep](assets/choice.png)

You see this question when you press Start and something is already different, even if only one
side changed. Studio may have been closed without saving, so Script Watch does not guess.
While you work, a change on one side is copied to the other without asking.

## How do I stop or remove it?

**Stop:** press **Stop** in Studio. Then close the black window.

**Remove:**

1. Close Studio and the black window.
2. Delete `ScriptWatch.lua` from your Studio plugins folder. In Studio: **Plugins** tab,
   **Plugins Folder**.
3. Delete the Script Watch folder. **Move `Games` somewhere else first if you want to keep your files.**

**New version:** extract it, then move your old `Games` folder into the new folder before you start it.
If you start with an empty `Games` folder, your scripts are copied from Studio again.

## Is it safe?

- Nothing is copied before you press **Start**. It is off each time Studio opens.
- It talks only to your own PC (`127.0.0.1`). Nothing is sent to the internet. No accounts, no tracking.
- It needs no admin rights and changes no Windows settings.
- Each game has its own folder, tied to its PlaceId. Another game cannot write into it.
- Something is saved in `.script-watch\backup` inside the game's folder before it is replaced.
  Delete old backups yourself.
- A script that changed since it was last read is not overwritten.
- More than 5 removals at once are not done until you choose.
- New and removed scripts can be undone in Studio. Edits can be undone in the script editor.
- Other programs on your PC can talk to it. Use it on a PC you trust.
- You can read all of the code: `app\ScriptWatch.ps1` and `app\ScriptWatch.lua`.

The launcher starts PowerShell with `-ExecutionPolicy Bypass` for that one run only.
Your PC's settings are not changed.

## Do you need this?

Roblox has its own free [Script Sync](https://create.roblox.com/docs/en-us/scripting/sync).
It is official and simpler. Try it first. Script Watch adds backups, a question before
differences are overwritten, a Start button and a status command. Do not use both on the same scripts.

## Problems

| You see | Do this |
| --- | --- |
| Not running: double-click Start Script Watch | Start it, and keep the black window open. |
| The black window seems frozen | Click in it and press Enter. Clicking in it pauses it. |
| Already running | Use the window that is already open. |
| Another program is using port ... | See "Change the port" below. |
| Windows did not let Script Watch run | A work or school PC may block scripts. Ask who manages it. |
| Open in another Studio window | Close the other one, wait 15 seconds, press Start. |
| Two folders in Games belong to this game | Move the extra one out of `Games`. |
| "Not synced" in the window | Rename the script it names. |
| Nothing happens in Play mode | Stop the play test. |

Scripts that are not synced are left alone on both sides: names that cannot be file names
(such as `a/b` or `CON`), two scripts with the same name in one place, names that differ only
in capital letters, RunContext Plugin, a ModuleScript named like `x.server`, and a script
named `init`. Names in Thai and other languages work.

## Details

### Settings a file cannot hold

A file cannot store **Disabled**, **attributes** or **tags**. Editing the text keeps them in Studio.
Script Watch does not remove a script that has them, so change its type in Studio.
If you delete such a script in Studio, its file is deleted too, and these settings are not in the backup.

### Limits

- Only scripts are synced. Empty folders are not synced or removed.
- A renamed or moved script is one removed script and one new one.
- Files must be UTF-8 without BOM.
- Very long names or deep folders may go past the Windows path limit. They are reported.
- If Studio does not report for 15 seconds (for example in Play mode), another window on the
  same game may take over. It asks about anything that is different.
- With Team Create, a teammate's edit is copied to your files after 15 seconds without changes.

### Change the port

The default port is 34875. To use another, make a file `port.txt` next to **Start Script Watch**
with only the number in it. Type the same number under **Advanced** in the Script Watch window.

### Two copies of the plugin

If you have the Creator Store copy and the copy the launcher installs, only one shows a window
and syncs: the newer one.

### Command line

For developers and tools, in the Script Watch folder:

    powershell -NoProfile -ExecutionPolicy Bypass -File app\ScriptWatch.ps1 status
    powershell -NoProfile -ExecutionPolicy Bypass -File app\ScriptWatch.ps1 status -Json
    powershell -NoProfile -ExecutionPolicy Bypass -File app\ScriptWatch.ps1 version

Exit codes of `status`: `0` no differences, `1` differences, `2` unknown.

### Build and test

    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-ScriptWatch.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\build_release.ps1

Add `-Final` to the build for publishing. It stops while the download link is missing.

## License

MIT. See `LICENSE`.
