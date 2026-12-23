;;; org-to-rendercv.el --- Export resume.org to RenderCV YAML -*- lexical-binding: t; -*-

;; Author: Shreyas Ragavan
;; Keywords: tools, convenience, outlines
;; Package-Requires: ((emacs "29.1") (org "9.6"))

;;; Commentary:

;; This exporter is the glue between the human-editable source (`resume.org')
;; and the RenderCV build pipeline.  The pipeline is:
;;
;;   resume.org  --(C-c r r)-->  src/Shreyas_Ragavan_Resume.yaml  --(rendercv)-->  PDF/HTML/MD/Typst/PNG
;;
;; Design choices worth knowing:
;;
;; * The YAML is a build artifact, not a source file.  Every invocation of
;;   `resume/org-to-rendercv' overwrites it from scratch.  Hand edits will
;;   be lost.  Edit `resume.org' and regenerate.
;;
;; * Personal info (name, email, phone, LinkedIn, GitHub, ...) is read from
;;   file-level `#+CV_*' keywords rather than derived from the first headline.
;;   Keywords survive refiling and are cheap to extract with
;;   `org-collect-keywords'.
;;
;; * Entry metadata (company, period, location, institution) lives in org
;;   property drawers so the content body stays a clean bullet list.
;;
;; * The `design:' block is inlined here (see `resume/design-block') rather
;;   than kept in a separate file because it is tightly coupled to the
;;   custom theme in `src/orgrendercv/' and should change in lockstep with
;;   it.  Keeping it here means a single `C-c r r' re-emits both content
;;   and design atomically.
;;
;; * The render command is executed via `compile' so Typst/RenderCV errors
;;   land in a familiar compilation buffer with next-error support.
;;
;; Entry points: `resume/org-to-rendercv', `resume/open-pdf',
;; `resume/open-output-dir', and the `resume-rendercv-mode' minor mode that
;; binds them under the `C-c r' prefix.  Enabled per-project via
;; `.dir-locals.el'.

;;; Code:

;;; Personal info extraction

(defun resume/extract-personal-info ()
  "Return an alist of personal info from #+CV_* org keywords.

Reads the following file-level keywords from the current buffer:
  #+CV_NAME:     Full name
  #+CV_EMAIL:    Email address
  #+CV_PHONE:    Phone number (international format)
  #+CV_WEBSITE:  Personal website URL
  #+CV_LINKEDIN: LinkedIn username (not the full URL)
  #+CV_GITHUB:   GitHub username (not the full URL)"
  (let ((kws (org-collect-keywords
              '("CV_NAME" "CV_EMAIL" "CV_PHONE"
                "CV_WEBSITE" "CV_LINKEDIN" "CV_GITHUB" "CV_VIA_BLURB"))))
    (list
     (cons 'name      (cadr (assoc "CV_NAME"      kws)))
     (cons 'email     (cadr (assoc "CV_EMAIL"     kws)))
     (cons 'phone     (cadr (assoc "CV_PHONE"     kws)))
     (cons 'website   (cadr (assoc "CV_WEBSITE"   kws)))
     (cons 'linkedin  (cadr (assoc "CV_LINKEDIN"  kws)))
     (cons 'github    (cadr (assoc "CV_GITHUB"    kws)))
     (cons 'via_blurb (cadr (assoc "CV_VIA_BLURB" kws))))))

;;; Org-mode tree parsing

(defun resume/get-top-level-heading (title)
  "Return the org element for the top-level heading with TITLE (case-insensitive)."
  (org-element-map (org-element-parse-buffer) 'headline
    (lambda (hl)
      (when (and (= 1 (org-element-property :level hl))
                 (string-equal-ignore-case
                  (org-element-interpret-data (org-element-property :title hl))
                  title))
        hl))
    nil t))

(defun resume/get-children (heading)
  "Return a list of direct child headlines of HEADING element."
  (org-element-map (org-element-contents heading) 'headline
    (lambda (hl)
      (when (= 2 (org-element-property :level hl))
        hl))
    nil))

(defun resume/headline-text (hl)
  "Return plain text of headline HL title."
  (string-trim
   (substring-no-properties
    (org-element-interpret-data (org-element-property :title hl)))))

(defun resume/headline-bullets (hl)
  "Return list of plain-text bullet strings under headline HL."
  (let (bullets)
    (org-element-map (org-element-contents hl) 'item
      (lambda (item)
        (let ((text (org-element-map (org-element-contents item) 'paragraph
                      (lambda (p)
                        (string-trim
                         (substring-no-properties
                          (org-element-interpret-data p))))
                      nil t)))
          (when text (push text bullets)))))
    (nreverse bullets)))

;;; Org-mode → markdown conversion for highlights

(defun resume/org-to-md (text)
  "Convert org-mode inline markup to markdown in TEXT.
Handles *bold* → **bold** conversion."
  ;; Org bold: *text* → markdown bold: **text**
  (replace-regexp-in-string
   "\\*\\([^*\n]+\\)\\*"
   "**\\1**"
   text))

;;; YAML helpers

(defun resume/yaml-string (s)
  "Return S as a double-quoted YAML string with internal quotes escaped."
  (format "\"%s\"" (replace-regexp-in-string "\"" "\\\\\"" (or s ""))))

(defun resume/yaml-indent (level text)
  "Indent TEXT by LEVEL * 2 spaces."
  (let ((prefix (make-string (* level 2) ?\s)))
    (mapconcat (lambda (line) (concat prefix line))
               (split-string text "\n")
               "\n")))

;;; Section formatters

(defun resume/format-summary (heading)
  "Format the SUMMARY section from org HEADING."
  (let* ((children (resume/get-children heading))
         ;; Try children bullets first, else paragraph text
         (text
          (or
           ;; Check for direct paragraph text in the section body
           (let ((para (org-element-map (org-element-contents heading) 'paragraph
                         (lambda (p)
                           (string-trim
                            (substring-no-properties
                             (org-element-interpret-data p))))
                         nil t)))
             (when (and para (not (string-empty-p para))) para))
           ;; Fall back to first child heading text
           (when children
             (resume/headline-text (car children))))))
    (when text
      (format "    summary:\n      - %s\n"
              (resume/yaml-string (resume/org-to-md text))))))

(defun resume/format-skills (heading)
  "Format the SKILLS section from org HEADING.
Each bullet is expected to look like '*Label:* details ...' in org
source.  The label/details split lets RenderCV render skills as a
two-column table."
  (let ((items
         (org-element-map (org-element-contents heading) 'item
           (lambda (item)
             (let ((raw (string-trim
                         (substring-no-properties
                          (org-element-interpret-data
                           (car (org-element-contents item)))))))
               ;; The regex tolerates the closing org bold marker landing
               ;; either before or after the colon (users write both
               ;; "*Label:* details" and "*Label*: details"), so we strip
               ;; the optional `*' on each side of `:'.
               (when (string-match
                      "\\*?\\([^*:]+\\)\\*?:\\*?\\s-*\\(.*\\)" raw)
                 (list (string-trim (match-string 1 raw))
                       (string-trim (match-string 2 raw)))))))))
    (when items
      (concat "    skills:\n"
              (mapconcat
               (lambda (item)
                 (when item
                   (format "      - label: %s\n        details: %s\n"
                           (resume/yaml-string (car item))
                           (resume/yaml-string (cadr item)))))
               items
               "")))))

(defun resume/format-experience-entry (hl)
  "Format one ExperienceEntry YAML block from org headline HL.
The org headline text becomes the RenderCV `position' field; company,
period, and location come from the entry's property drawer.  Bullets
under the headline are emitted as `highlights' with org bold converted
to markdown bold so the Typst renderer picks them up."
  (let* ((position (resume/headline-text hl))
         (company  (org-element-property :COMPANY hl))
         (period   (org-element-property :PERIOD hl))
         (location (org-element-property :LOCATION hl))
         (bullets  (resume/headline-bullets hl))
         ;; Parse "Mon YYYY - Mon YYYY" or "Mon YYYY - Present"
         (dates    (resume/parse-period period)))
    (concat
     (format "      - company: %s\n" (resume/yaml-string company))
     (format "        position: %s\n" (resume/yaml-string position))
     (when location
       (format "        location: %s\n" (resume/yaml-string location)))
     (format "        start_date: %s\n" (car dates))
     (format "        end_date: %s\n" (cdr dates))
     (when bullets
       (concat "        highlights:\n"
               (mapconcat
                (lambda (b)
                  (format "          - %s\n"
                          (resume/yaml-string (resume/org-to-md b))))
                bullets ""))))))

(defun resume/format-education-entry (hl)
  "Format one EducationEntry YAML block from org headline HL.
The headline text is split on the first `.' into degree and area
(e.g. `MS. Advanced Mechanical Engineering' → degree `MS', area
`Advanced Mechanical Engineering') so the theme can style them
separately.  See `resume/parse-degree-title'."
  (let* ((raw-title (resume/headline-text hl))
         ;; Split "DEGREE. Area" → degree + area
         (degree-area (resume/parse-degree-title raw-title))
         (degree      (car degree-area))
         (area        (cdr degree-area))
         (institution (org-element-property :INSTITUTION hl))
         (period      (org-element-property :PERIOD hl))
         (location    (org-element-property :LOCATION hl))
         (dates       (resume/parse-period period)))
    (concat
     (format "      - institution: %s\n" (resume/yaml-string institution))
     (format "        area: %s\n" (resume/yaml-string area))
     (format "        degree: %s\n" (resume/yaml-string degree))
     (when location
       (format "        location: %s\n" (resume/yaml-string location)))
     (format "        start_date: %s\n" (car dates))
     (format "        end_date: %s\n" (cdr dates)))))

;;; Date parsing helpers

(defun resume/month-number (abbr)
  "Return zero-padded month number string for month abbreviation ABBR."
  (let ((months '(("jan" . "01") ("feb" . "02") ("mar" . "03")
                  ("apr" . "04") ("may" . "05") ("jun" . "06")
                  ("jul" . "07") ("aug" . "08") ("sep" . "09")
                  ("oct" . "10") ("nov" . "11") ("dec" . "12"))))
    (cdr (assoc (downcase (substring abbr 0 3)) months))))

(defun resume/parse-single-date (date-str)
  "Parse DATE-STR like 'Jun 2022' or 'Present' into YYYY-MM or 'present'."
  (let ((trimmed (string-trim date-str)))
    (if (string-equal-ignore-case trimmed "present")
        "present"
      (when (string-match "\\([A-Za-z]+\\)\\s-+\\([0-9]\\{4\\}\\)" trimmed)
        (format "%s-%s"
                (match-string 2 trimmed)
                (resume/month-number (match-string 1 trimmed)))))))

(defun resume/parse-period (period)
  "Parse PERIOD string 'Mon YYYY - Mon YYYY' into (start . end) cons.
The trailing end may be 'Present' (case-insensitive) and is passed through
as the literal string 'present', which is what RenderCV expects."
  (when period
    (if (string-match "\\(.+\\)\\s-+-+\\s-*\\(.+\\)" period)
        ;; Match-data is global in Emacs.  `resume/parse-single-date' calls
        ;; `string-match' internally, which would clobber match groups 1
        ;; and 2 if we read them lazily inside the `cons' form.  Bind both
        ;; captures to locals first — this was a real bug before this
        ;; rewrite: end dates silently collapsed onto start dates.
        (let ((s1 (match-string 1 period))
              (s2 (match-string 2 period)))
          (cons (resume/parse-single-date s1)
                (resume/parse-single-date s2)))
      (cons period "present"))))

(defun resume/parse-degree-title (title)
  "Parse 'DEGREE. Area Title' into (degree . area) cons.
Examples:
  'MS. Advanced Mechanical Engineering' → ('MS' . 'Advanced Mechanical Engineering')
  'B.Tech. Automotive Design' → ('B.Tech' . 'Automotive Design')"
  (cond
   ;; Match patterns like "MS. " or "B.Tech. "
   ((string-match "^\\([A-Za-z.]+\\)\\.\\s-+\\(.*\\)$" title)
    (cons (string-trim (match-string 1 title))
          (string-trim (match-string 2 title))))
   ;; Fallback: whole title as area, empty degree
   (t (cons "" title))))

;;; Main YAML generation

(defun resume/generate-yaml (info)
  "Generate the full RenderCV YAML string from INFO alist."
  (let* ((name      (alist-get 'name info))
         (email     (alist-get 'email info))
         (phone     (alist-get 'phone info))
         (website   (alist-get 'website info))
         ;; CV_LINKEDIN and CV_GITHUB store plain usernames, not full URLs
         (linkedin  (alist-get 'linkedin info))
         (github    (alist-get 'github info))
         (via_blurb (alist-get 'via_blurb info))
         (tree     (org-element-parse-buffer))
         (summary-hl   (resume/get-top-level-heading "SUMMARY"))
         (skills-hl    (resume/get-top-level-heading "SKILLS"))
         (exp-hl       (resume/get-top-level-heading "EXPERIENCE"))
         (edu-hl       (resume/get-top-level-heading "EDUCATION"))
         (exp-entries  (when exp-hl (resume/get-children exp-hl)))
         (edu-entries  (when edu-hl (resume/get-children edu-hl))))
    (concat
     "# yaml-language-server: $schema=https://raw.githubusercontent.com/rendercv/rendercv/refs/tags/v2.6/schema.json\n"
     "cv:\n"
     (format "  name: %s\n" (resume/yaml-string name))
     (when (and via_blurb (not (string-empty-p via_blurb)))
       (format "  headline: %s\n" (resume/yaml-string via_blurb)))
     (format "  email: %s\n" (resume/yaml-string email))
     ;; RenderCV's built-in `phone' field validates as a single E.164
     ;; number, which rejects things like "+1 647-... / +91 98..." that we
     ;; use when a candidate holds two numbers in different countries.
     ;; When the `#+CV_PHONE' keyword contains a slash, we split on it
     ;; and fall back to a `custom_connections' entry below so both
     ;; numbers render in the header without tripping validation.
     (let* ((phones (mapcar #'string-trim (split-string phone "/")))
            (multi  (> (length phones) 1)))
       (if multi
           ""
         (format "  phone: %s\n" (resume/yaml-string phone))))
     (format "  website: %s\n" website)
     "  social_networks:\n"
     (format "    - network: LinkedIn\n      username: %s\n" linkedin)
     (format "    - network: GitHub\n      username: %s\n" github)
     ;; Dual-phone fallback — see the comment on the single-phone branch above.
     (let* ((phones (mapcar #'string-trim (split-string phone "/"))))
       (when (> (length phones) 1)
         (concat "  custom_connections:\n"
                 (format "    - fontawesome_icon: phone\n      placeholder: %s\n      url: null\n"
                         (resume/yaml-string (mapconcat #'identity phones " / "))))))
     "\n  sections:\n"
     ;; Summary
     (when summary-hl (resume/format-summary summary-hl))
     "\n"
     ;; Skills
     (when skills-hl (resume/format-skills skills-hl))
     "\n"
     ;; Experience
     (when exp-entries
       (concat "    experience:\n"
               (mapconcat #'resume/format-experience-entry exp-entries "")))
     "\n"
     ;; Education
     (when edu-entries
       (concat "    education:\n"
               (mapconcat #'resume/format-education-entry edu-entries "")))
     "\n"
     ;; Design section (static — matches src/Shreyas_Ragavan_Resume.yaml)
     (resume/design-block))))

(defun resume/design-block ()
  "Return the static design: YAML block.
This block is inlined as a string literal (rather than templated out
of individual defcustoms) because the design is tightly coupled to the
custom theme in `src/orgrendercv/' — renaming a key or switching
Typst syntax here must land together with a matching change in the
theme templates.  If you need to tweak visuals, edit this block and
the theme files in the same commit."
  "design:
  theme: orgrendercv
  page:
    size: a4
    top_margin: 0.5in
    bottom_margin: 0.5in
    left_margin: 0.5in
    right_margin: 0.5in
    show_footer: true
    show_top_note: false
  colors:
    body: \"rgb(89, 89, 89)\"
    name: \"rgb(37, 99, 149)\"
    headline: \"rgb(52, 73, 94)\"
    connections: \"rgb(52, 73, 94)\"
    section_titles: \"rgb(37, 99, 149)\"
    links: \"rgb(22, 160, 133)\"
    footer: \"rgb(127, 140, 141)\"
  typography:
    font_family:
      body: Source Sans 3
      name: Source Sans 3
      headline: Source Sans 3
      connections: Source Sans 3
      section_titles: Source Sans 3
    font_size:
      body: 10pt
      connections: 9pt
    alignment: justified
  header:
    alignment: center
    space_below_name: 0.3cm
    space_below_headline: 0.3cm
    space_below_connections: 0.4cm
    connections:
      show_icons: true
      separator: \" | \"
      space_between_connections: 0.2cm
      phone_number_format: international
  section_titles:
    type: with_partial_line
    space_above: 0.5cm
    space_below: 0.25cm
  sections:
    space_between_regular_entries: 0.8em
    show_time_spans_in: []
  entries:
    date_and_location_width: 3.5cm
    short_second_row: false
    highlights:
      bullet: \"•\"
      space_above: 0.12cm
      space_between_items: 0.05cm
  templates:
    footer: \"PAGE_NUMBER/TOTAL_PAGES\"
    experience_entry:
      main_column: \"**POSITION** | COMPANY\\nHIGHLIGHTS\"
      date_and_location_column: \"DATE\"
    education_entry:
      main_column: \"**DEGREE** AREA, INSTITUTION | LOCATION\\nHIGHLIGHTS\"
      degree_column: null
      date_and_location_column: \"DATE\"
")

;;; Customization

(defgroup resume-rendercv nil
  "Export resume.org to RenderCV YAML and render."
  :group 'tools
  :prefix "resume-rendercv-")

(defcustom resume-rendercv-yaml-path "src/Shreyas_Ragavan_Resume.yaml"
  "Path to the generated RenderCV YAML, relative to project root.
Project root is the directory containing `.dir-locals.el'."
  :type 'string
  :group 'resume-rendercv)

(defcustom resume-rendercv-output-dir "output"
  "Directory for rendered outputs, relative to project root.
Absolute paths are also honored. Created on demand."
  :type 'string
  :group 'resume-rendercv)

(defcustom resume-rendercv-pdf-viewer #'resume-rendercv-open-pdf-in-emacs
  "Function used to open the rendered PDF.
Called with a single absolute path argument.
Alternatives: `browse-url' (hand off to OS default), `find-file'
(plain find-file without auto-revert)."
  :type 'function
  :group 'resume-rendercv)

(defun resume-rendercv-open-pdf-in-emacs (path)
  "Open PATH in Emacs; if already visited, revert to show the latest content."
  (let ((buf (find-buffer-visiting path)))
    (if buf
        (progn
          (with-current-buffer buf
            (revert-buffer t t t))
          (pop-to-buffer buf))
      (find-file path))))

;;; Path helpers

(defun resume-rendercv--project-root ()
  "Return absolute project-root directory (where `.dir-locals.el' lives).
Falls back to the buffer file's directory, then `default-directory'."
  (file-name-as-directory
   (or (locate-dominating-file
        (or (buffer-file-name) default-directory)
        ".dir-locals.el")
       (and (buffer-file-name) (file-name-directory (buffer-file-name)))
       default-directory)))

(defun resume-rendercv--yaml-abs-path ()
  "Return the absolute YAML path."
  (expand-file-name resume-rendercv-yaml-path (resume-rendercv--project-root)))

(defun resume-rendercv--output-abs-dir ()
  "Return the absolute output directory path."
  (file-name-as-directory
   (expand-file-name resume-rendercv-output-dir (resume-rendercv--project-root))))

(defun resume-rendercv--output-basename ()
  "Return the basename shared by all rendered outputs (sans extension)."
  (file-name-base resume-rendercv-yaml-path))

(defun resume-rendercv--pdf-abs-path ()
  "Return the absolute path to the rendered PDF."
  (expand-file-name (concat (resume-rendercv--output-basename) ".pdf")
                    (resume-rendercv--output-abs-dir)))

;;; Top-level commands

;;;###autoload
(defun resume/org-to-rendercv ()
  "Export current resume.org buffer to YAML and render via rendercv.
Writes `resume-rendercv-yaml-path' then runs `rendercv render' in a
compilation buffer, directing all output formats to
`resume-rendercv-output-dir'."
  (interactive)
  (unless (eq major-mode 'org-mode)
    (user-error "This command must be run from an org-mode buffer"))
  (let* ((project-root (resume-rendercv--project-root))
         (yaml-path    (resume-rendercv--yaml-abs-path))
         (yaml-dir     (file-name-directory yaml-path))
         (output-dir   (resume-rendercv--output-abs-dir))
         (base         (resume-rendercv--output-basename))
         ;; Prefer the project's .venv/bin/rendercv over `uv run rendercv'.
         ;; macOS GUI Emacs inherits a stripped-down PATH from launchd that
         ;; typically does not include uv's install location, so `uv run'
         ;; fails with "command not found".  The absolute venv path sidesteps
         ;; PATH entirely.  We fall back to `uv run' for the first-render
         ;; case where the venv has not been synced yet.
         (venv-rendercv (expand-file-name ".venv/bin/rendercv" project-root))
         (rendercv-cmd (if (file-executable-p venv-rendercv)
                           (shell-quote-argument venv-rendercv)
                         "uv run rendercv"))
         (info (with-current-buffer (current-buffer)
                 (resume/extract-personal-info)))
         (yaml (with-current-buffer (current-buffer)
                 (org-element-cache-reset)
                 (resume/generate-yaml info))))
    (make-directory yaml-dir t)
    (make-directory output-dir t)
    (with-temp-file yaml-path
      (insert yaml))
    (message "Wrote %s" yaml-path)
    (let* ((out-rel (file-name-as-directory
                     (file-relative-name output-dir yaml-dir)))
           (p (lambda (ext)
                (shell-quote-argument (concat out-rel base ext))))
           (default-directory yaml-dir)
           (compile-command
            (format "%s render %s -pdf %s -md %s -html %s -typ %s -png %s"
                    rendercv-cmd
                    (shell-quote-argument (file-name-nondirectory yaml-path))
                    (funcall p ".pdf")
                    (funcall p ".md")
                    (funcall p ".html")
                    (funcall p ".typ")
                    (funcall p ".png"))))
      (compile compile-command))))

;;;###autoload
(defun resume/open-pdf ()
  "Open the rendered PDF with `resume-rendercv-pdf-viewer'."
  (interactive)
  (let ((pdf (resume-rendercv--pdf-abs-path)))
    (unless (file-readable-p pdf)
      (user-error "PDF not found at %s — run `resume/org-to-rendercv' first" pdf))
    (funcall resume-rendercv-pdf-viewer pdf)))

;;;###autoload
(defun resume/open-output-dir ()
  "Open the rendercv output directory in dired."
  (interactive)
  (let ((dir (resume-rendercv--output-abs-dir)))
    (unless (file-directory-p dir)
      (user-error "Output directory %s does not exist yet" dir))
    (dired dir)))

;;; Minor mode wrapper

(defvar resume-rendercv-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c r r") #'resume/org-to-rendercv)
    (define-key map (kbd "C-c r o") #'resume/open-pdf)
    (define-key map (kbd "C-c r O") #'resume/open-output-dir)
    map)
  "Keymap for `resume-rendercv-mode'.")

;;;###autoload
(define-minor-mode resume-rendercv-mode
  "Minor mode for exporting resume.org via rendercv.
Bindings:
  C-c r r   Regenerate the YAML and render.
  C-c r o   Open the rendered PDF.
  C-c r O   Open the output directory in dired."
  :lighter " RenderCV"
  :keymap resume-rendercv-mode-map)

(provide 'org-to-rendercv)
;;; org-to-rendercv.el ends here
