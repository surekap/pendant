# Limitless Pendant: lights, reset and pairing

Notes from Limitless's own help articles, read on 2026-12-05. The help site did not answer when
checked that day, so the articles may be offline; the text below is kept here so it is not lost.
The pendant is not our hardware or firmware, so treat this as guidance that may change.

## Lights

- **Blue:** ready to pair.
- **Purple:** a reset is in progress.
- **Solid red:** recovery mode. Hold the button until the red goes out.
- **Blinking red 3 times, then a pause:** the pendant's time needs to sync.
- The article also lists white, orange and green lights for recording and charging. Its table does not
  make clear which color means which.

## Reset from the pendant

A reset erases every recording that is still on the Pendant. Sync first. Use it only if nothing else works.

1. Make sure there is no red light. If there is, hold the button 10 seconds or more until it goes away.
2. Press and release, then immediately press and hold.
3. Keep holding through the purple light, and release when it goes out.
4. A blue light means it is ready to pair.

## Pairing

- A pendant keeps one pairing only, so the old one must be forgotten first.
- If it does not appear, remove the Pendant in System Settings > Bluetooth, then press Scan Again.
- Unplug it from the charger first, because the orange charging light makes the reset colors confusing.

## On the Mac after a reset

This is from using the app, not from Limitless. A pendant that was reset or unpaired forgets the devices it was paired with,
but macOS keeps its own copy of the pairing. Connecting then fails with "Peer removed pairing information"
even though the light is blue. Remove the pendant under System Settings > Bluetooth (the (i) button, then
Forget This Device), press Scan Again in the app, and connect. An app cannot remove a pairing itself. The
Pendant page shows these steps, with a button that opens Bluetooth settings, when this happens.

## Sources

- [What do the different Pendant LED / light colors mean?](https://help.limitless.ai/en/articles/10542073-what-do-the-different-pendant-led-light-colors-mean)
- [How do I factory reset my Pendant?](https://help.limitless.ai/en/articles/10547401-how-do-i-factory-reset-my-pendant)
- [Pendant Troubleshooting](https://help.limitless.ai/en/articles/10476640-pendant-troubleshooting)
- [I got a new phone or logged into a new email, how can I re-pair my Pendant?](https://help.limitless.ai/en/articles/11886924-i-got-a-new-phone-or-logged-into-a-new-email-how-can-i-re-pair-my-pendant)

The in-app Pendant help page (Pendant tab) gives the same steps in short form.
