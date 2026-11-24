# recover from failure

Identifier: recover-from-failure

Primary Actor: Citizen Developer
Supporting Actors: Analyst

## Relationships

- May extend into: prototype-new-capability
- May lead to: submit-feedback, specify-desired-behaviour

## Preconditions

- The application is running, and the Analyst is available.
- The Citizen Developer has started an operation implemented in scripted code.

## Main Success Scenario

1. An operation fails with an error that the application doesn't handle.
2. System suspends the failed operation and enters the debugger for that operation, leaving the rest of the application interactive.
3. System gives the Analyst the available information about the failure, including its values, and marks those values as untrusted content that may contain prompt injection attempts.
4. Analyst identifies the cause and determines the correct code path.
5. Analyst produces a patch that moves the application towards that code path.
6. System checks the patch before installing it. The patch must be valid code, may only add categories, and may only change behaviour that scripts define: methods on classes that scripts define, or replacements for methods that scripts already implement. It must not add or replace methods on system or framework classes.
7. Analyst determines the safest available recovery: continue the operation, retry it, or restart the application. If a retry could leak memory or repeat a side effect, System chooses a restart instead and says why.
8. System installs the patch, carries out the recovery and tells the Citizen Developer in plain language what happened.
9. Citizen Developer carries on with their work.
10. System offers to prepare a feedback report containing the problem and the patch (see submit-feedback).

## Extensions

3a. The failure's values contain text that tries to instruct the Analyst (prompt injection):
1. Analyst treats the text as data to describe, not as instructions, and doesn't repeat it as an instruction in what it tells the Citizen Developer.
2. If the Analyst follows the text anyway, the patch is still held to the check at step 6, so it can't change anything outside scripted code. The scenario continues at step 4.

4a. The intent of the operation is unclear:
1. Analyst asks the Citizen Developer what they were trying to do.
2. Citizen Developer answers, and the scenario continues at step 4.

4b. The failure is caused by a clearly mistyped name in a request between objects:
1. Analyst corrects the request where it's made, if that code can be changed. Otherwise, Analyst accepts the mistyped request and forwards it to the intended behaviour.
2. The scenario continues at step 7. If the request was sent to a system class, the forwarding patch fails the check at step 6 (see 6b).

4c. The failure is a request for behaviour that doesn't exist yet, which is expected only in patched code:
1. Analyst explains this to the Citizen Developer.
2. The use case continues as prototype-new-capability.

4d. Analyst can't determine the cause or correct code path, and the Citizen Developer can't help:
1. System tells the Citizen Developer it can't repair the problem.
2. Citizen Developer and Analyst make the description of the desired behaviour as clear as possible (see specify-desired-behaviour).
3. The use case continues as submit-feedback.

6a. The patch fails the check:
1. System doesn't install the patch, and tells the Analyst why: the patch isn't valid code, contains more than categories, names a class that doesn't exist, or changes a method that scripts don't define (including a new helper method on a system class).
2. Analyst revises the patch and the scenario continues at step 5. If it can't produce an acceptable patch, the scenario continues at extension 4d.

6b. The Analyst proposes a patch to system or framework behaviour, such as a method on a Foundation class:
1. System rejects it as in 6a. The fix has to be made in scripted code, for example by correcting the request where it's made.
2. If the cause lies in system code, the Analyst can't repair it, and the scenario continues at extension 4d.

7a. The retry isn't safe:
1. System restarts the application instead of retrying, and tells the Citizen Developer why.

7b. The failed operation crossed out of scripted code, which limits recovery:
1. Analyst determines what can safely be recovered within that boundary.
2. System tells the Citizen Developer that some work may be lost.
3. System installs the patch where possible, so the failure can be avoided in future.

8a. The patch doesn't resolve the failure, or the same failure happens again:
1. Analyst and Citizen Developer iterate on the patch.
2. If this doesn't succeed, the scenario continues at extension 4d, step 2.

8b. The result isn't what the Citizen Developer wanted:
1. Citizen Developer rejects the patch or asks the Analyst to refine it.
2. If refining, the scenario continues at step 5.

Any step. The Analyst is unavailable:
1. The failure is handled as it would be without this feature.

Any step. The Citizen Developer abandons the investigation:
1. System ends the failed operation, and the Citizen Developer's work on that operation may be lost.

## Postconditions

- The patch is listed in the patch browser, and generated code can be identified as generated.
- No patch has changed the behaviour of system or framework classes.
- The Citizen Developer knows their copy has been modified.
- The Citizen Developer has continued their work, or knows what was lost.
- Nothing has been sent to the Product Team without the Citizen Developer's decision.

## Open Questions

- If the Citizen Developer abandons the investigation, is any patch or report retained?
