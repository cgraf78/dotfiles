# SSH Merge Hook

This directory declares the `ssh` merge-hook instance. Its declarative source
family is `config.d/`, which contains ordered SSH config fragments. Prefer
`*.ssh_config` fragments for editor highlighting; the hook still accepts
legacy `*.ssh-config` fragments.

`00-github.ssh_config` connects `git@github.com`, and private overlays' aliases
for it, through port 443 of `ssh.github.com` when an SSH server answers there,
and on port 22 with a time limit otherwise. The check takes about 0.3 seconds,
and up to three when the network drops port 443.

The executable hook implementation lives at
`~/.local/lib/dotfiles/merge-hooks.d/ssh.sh`.
