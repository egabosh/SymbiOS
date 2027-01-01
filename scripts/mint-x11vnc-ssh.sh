#!/bin/bash
# Copyright (c) 2026, Oliver Bohlen
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.
#
# mint-x11vnc-ssh.sh - start a VNC server with the current user's X11 desktop
# piped through SSH into a tmux session (x11vnc2ssh).
#
# Usage: x11vnc-ssh.sh [userathost] [port]
#   userathost  target host for the SSH tunnel (default: first line of
#               /etc/x11vnc-ssh-target, else the local hostname)
#   port        SSH port of the target (default: 8081)
#
# The remote side must accept public-key login and forward port 5900 back to
# the local machine; a VNC client then connects to localhost:5900 through the
# tunnel. All messages go to stderr.

set -o pipefail

function f_log {
  printf '%s\n' "$*" >&2
}

function f_error {
  printf 'ERROR: %s\n' "$*" >&2
}

userathost="$1"
port="$2"

if [ -z "$userathost" ]
then
  [ -s "/etc/x11vnc-ssh-target" ] && userathost=$(head -n1 /etc/x11vnc-ssh-target)
  [ -z "$userathost" ] && userathost=$(hostname)
fi
[ -z "$port" ] && port=8081

# x11vnc mirrors an X11 session; on a Wayland session it sees nothing.
if [ "${XDG_SESSION_TYPE:-}" = "wayland" ]
then
  f_error "XDG_SESSION_TYPE=wayland: x11vnc only works on an X11 session."
  f_error "Log out and pick 'Cinnamon' (X11) at the login screen."
  exit 1
fi

# kill existing Session
tmux kill-session -t x11vnc2ssh >/dev/null 2>&1

sshopts="-p $port -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR -o PreferredAuthentications=publickey $userathost"

f_log "Testing SSH-Connection to $userathost:$port"
ssh $sshopts
if [ $? == 255 ]
then
  f_error "SSH connection could not be established!!"
  if ! [ -e ~/.ssh/id_ed25519.pub ]
  then
    f_log "Creating SSH PublicKey pair"
    ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519 -N "" -q
  fi
  f_log "Please provide the admin of the target server with the following PublicKey:"
  cat ~/.ssh/id_ed25519.pub
  echo "Press Enter/Return to exit"
  read x
  exit 255
fi

tmux new -s x11vnc2ssh \
  'echo "Service started! Press Enter/Return to exit"; read x ; tmux kill-session -t x11vnc2ssh' \; select-layout even-vertical\; \
  split-window -d "set -x ; ssh -N -o RemoteForward=\"5900 localhost:5900\" $sshopts; read x" \; select-layout even-vertical \; \
  split-window -d 'set -x ; x11vnc -q -nopw -auth guess -forever -loop -noxdamage -nomodtweak -noxkb -repeat -rfbport 5900 -shared -localhost ; read x' \; select-layout even-vertical
