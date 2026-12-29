;;; doom.el -*- lexical-binding: t; -*-
;; Load from Doom's config.el. Change this prefix if already in use.
(load! "roam-shell")
(map! :leader
      (:prefix ("o z" . "Roam")
       :desc "Browse workspaces" "r" #'roam-shell
       :desc "Switch sessions" "s" #'roam-shell-switch
       :desc "Add selection to draft" :v "a" #'roam-shell-add-region))
