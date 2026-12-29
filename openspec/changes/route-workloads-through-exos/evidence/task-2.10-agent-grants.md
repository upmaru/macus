# Task 2.10: agent projects and grants at exOS

Recorded on 28 December 2026. Everything ran against fixtures and an isolated store: no VM, no installed Macus and no real exOS.

`Macus.ExOS.AgentAccess` keeps exOS's owner grants in line with the agents in the store. **It does not start on an installed Macus**, because no release configures an exOS client, and nothing in Macus changes the route. On the direct route the server records no grant and sends nothing, and `macus mcp client` prints what it did before.

| Requirement | Test |
| --- | --- |
| The owner names the agent projects before a switch, which needs them. They cannot change while agents use exOS | `agent_projects_test.exs` |
| Connected agents get the reads in the agent projects, and nothing else | `each connected agent gets the reads in the agent projects, and no more` |
| Agreement for one of two agents. The other's grants and access stay as they were | `changes are allowed for the one of two agents the owner agrees to` |
| Refused grants: by the baseline, by exOS's answer, for one of two projects, or while exOS is down. No token is issued and the agent stays look only | `an agreement that exOS does not take`, the refusals |
| A lost answer that exOS confirms when asked counts as made, without a second request to change | `but has after all, as it says when asked, is made` |
| A lost answer that stays unknown fails the command. The grant is taken back, also after a restart and when the document arrives late. No document is sent twice | `without an answer …`, `that arrives late …`, `is taken back by a server that starts again …` |
| Removal while exOS is down. The token ends at once, the withdrawal is outstanding, and nothing is signed for the name until exOS confirms it | `by a removal while exOS is down is outstanding, and comes first when it is back` |
| Replacement with the same access needs nothing from exOS. Without changes, by token ID, by expiry and after a failed setup, the grants go | `the end of access` |
| Two switches with a rollback between them give no token more | `two switches with a rollback between them give no token more` |
| A policy that exOS lost is noticed at a start and while Macus runs. The reads come back, changes do not | `that exOS forgot …` |
| A token's expiry and the withdrawal it causes are stored together or not at all | `is not half recorded when a token expires` |
| After a rollback, a token without a count, from before the switch or issued on the exOS route reaches no instance through `/mcp`: read, write, exec, delete and native. Nothing reaches Incus or exOS | `a token from before it reaches no instance, by any operation` |
| A batch with one such step is refused whole. Host operations still run | the same test |
| Connecting the agent again gives it access, and a second switch and rollback ends it | `an agent works again once it is connected again, until the next one` |
| Without a switch, tokens with and without a count work as before | `without a switch a token without a count works as before` |
| A store that does not answer runs nothing | `an unknown route runs nothing` |
| `/live` shows an agent no activity while exOS still has a grant that was withdrawn. A topic that is open ends | `is refused to every token of an agent until exOS confirmed a withdrawal`, `ends while exOS still has a grant that was withdrawn` |
| An open activity topic ends when the token expires, before the store marks it as expired | `ends when the token expires` |
| After a rollback no token has the activity topic, and exOS is not asked | `is gone for every token after a rollback` |
| A wider baseline gives an agent the reads in the projects that it adds | `in one of two projects, and in the other once the baseline has it`, `in a project that the baseline adds while it takes another away` |
| It gives an earlier agreement to changes nothing, and other entries in the document stay | `a wider baseline …`, `everything else in the document stays` |
| Only `macus:owner` is signed, with the one policy scope of the request | `only the owner is signed, with one policy scope for each request` |
| The control socket shows open grants with their state and events | `the owner names the agent projects and sees what exOS has to confirm` |

The tests of an upgraded store without counts came with 2.9 and still pass. 39 guards were each broken once on purpose. A test failed for 38 of them. The other is a second check of the route count that the withdrawal at a rollback already covers. Five rules that end access to activity were broken in the same way, and a test failed for each.

## Not covered

- **Requests that are running when the route changes** end on the path where they began. Ending them first belongs to the command that changes the route (2.21).
- **The policy rules are a fixture**, written from exOS at `91e7f0c`. A run against real exOS belongs to 2.14.
- **No approval is relayed yet**, so nothing asks for outstanding withdrawals there (2.11).
- **The owner as approver and operator reader** is not in the owner grants yet (2.20). Macus keeps such entries if they are there. Until then no one can approve a create.
- **The first reads after a switch** wait for the first exchange with exOS, which starts within 30 seconds.
