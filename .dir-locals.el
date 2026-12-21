;;; Directory Local Variables
((org-mode
  . ((mode . resume-rendercv)
     (eval . (load-file
               (expand-file-name
                "org-to-rendercv.el"
                (locate-dominating-file
                 default-directory ".dir-locals.el")))))))
