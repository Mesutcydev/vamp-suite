Vamp for Omarchy
================

Vamp Sync      shares this PC, so your phone or another computer can control it
Vamp Control   controls another computer that runs Vamp Sync

Install
  1. Extract this zip.
  2. Open a terminal in the extracted folder and run:

       ./install.sh

  It installs both apps for your user, asks before it adds missing packages, and
  asks before it opens the firewall for your home network. Run it again to update.

Share this PC (Vamp Sync)
  Open Vamp Sync and click Start. On the other device choose this PC, compare the
  whole fingerprint on both screens, then approve. Other devices can only watch until
  you turn on the first switch (View Only changes to Remote control).

Control another computer (Vamp Control)
  Open Vamp Control, choose the computer, compare the fingerprint, and approve this
  PC in Vamp Sync on the other side. If it is not listed, type its address, for
  example 192.168.1.20.

Away from home
  Use Tailscale on both devices. Never open these ports on your router.

If something does not work
  Vamp Sync       settings > Export diagnostics
  Vamp Control    run  vamp-control  in a terminal and read the messages

Remove
  ./install.sh --uninstall

For 64-bit Intel and AMD PCs. Apache License 2.0. https://thevamp.app
