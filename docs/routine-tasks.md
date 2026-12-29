# Routine reports and tasks

## Set up the routine

1. Select your T3 workspace. Vela uses its existing agent and permissions. You can try a routine with just a project file and no additional MCP servers.
2. Choose **Routines → + → Templates → Action Review**. Write what the agent should check. For example, “Read the open items in STATUS.md. List overdue decisions and use each issue number as its stable ID. Leave the file unchanged.” Include any preferred language or account in your instructions.
3. Leave **Create actionable tasks** on to see individual findings. Vela adds the same [report instructions](../VelaCore/Sources/VelaCore/T3RoutineTask.swift) for every source. The instructions request a read-only check. T3 controls the agent’s actual permissions. Turning the option off keeps existing tasks.
4. Review the title, prompt, time and time zone. If a matching title appears, open the existing routine or choose **Create another copy**.
5. Tap **Save Paused**, then **Run Now** to try one check. Pull to refresh to read results without starting another run. Choose **Enable Schedule** and confirm when you want recurring checks.

## Review reports and follow up

Open the routine to see its status, recent runs and **Tasks from latest run** when available. **View Report** shows the available text and links. **Previous report** marks an older result. **Partial report** means T3 returned only part of the text. A successful run alone cannot tell you whether the agent checked every intended source.

**Open Routine Thread in Chat** opens the shared conversation where reports arrive. You can pin, settle or reopen it without interrupting the schedule. Vela hides **Archive** on that conversation while any routine uses it, even when paused. Manage the schedule itself with **Pause**, **Enable Schedule**, **Edit** or **Delete**.

In **Settings → Routines**, you can optionally turn on **Auto-settle routine threads** (off by default). When enabled, Vela calls `t3_thread_organize` (`settle`) on a routine’s bound conversation after a clean, completed scheduler run so finished routine threads do not collect in **Needs attention**. Vela skips auto-settling whenever the thread is already settled or archived, is still running or waiting/failed, has a malformed or incomplete report, has a newer manual follow-up turn after the routine run, is currently open in Chat or has an unsent draft or pending send, or was already auto-settled or manually reopened for that same run ID (only a strictly newer clean scheduler run can trigger it again). Failures to auto-settle are logged without interrupting routine sync.

## Work through tasks

The **Tasks** badge counts **Open** items in the active workspace. Tap a finding to check its deadline and report. **Open Source** is available when the report includes an HTTPS link that passes format checks. Vela shows the destination host before opening. Only continue if you recognize it.

**Handle in New Thread** opens an editable prompt in Chat. Review the prompt, model and any attachments. **Send** asks T3 to start a conversation. Once Vela confirms the link, the current task moves to **In Thread**. Settling the conversation settles that version of the task.

If delivery is uncertain, choose **Check Delivery** and then **Check Again** to look for the original conversation. Vela keeps the request ID across restarts, but the unsent draft and attachments are temporary. Use **Review Chat** before choosing **Abandon**. T3 may already have accepted the request, so starting over could create a duplicate.

If a booking deadline moves from Friday to Wednesday, the next check can bring the same task back to **Open** as **Updated**. **Open Thread** revisits the original conversation. An omitted item, empty check, partial or unavailable access, malformed report or failed run leaves outstanding tasks intact.

### What stays on this device

**Settle** acknowledges a task locally. **Reopen** brings it back. **Archive** mutes that obligation on this device, including future updates. These task actions leave the original source and the T3 conversation unchanged.

Your iPhone and iPad share T3 schedules, reports and conversations. Each keeps separate task decisions, badges and conversation links. After **Reset Vela on This Device** or a reinstall, tasks can reappear when reports load again, without their previous decisions or links.

## Existing routines

Title and schedule edits preserve the original task instructions. Editing the prompt of an opted-in routine replaces Vela’s old instructions with the generic format. Keep any source preferences, location names, language or rules for identifying items in the prompt itself. Reuse earlier source tokens, keys and parent IDs to match existing tasks and their conversation links.
