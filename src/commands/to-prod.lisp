(uiop:define-package #:40ants-lake/commands/to-prod
  (:use #:cl)
  (:import-from #:serapeum
                #:->)
  (:import-from #:asdf
                #:system-relative-pathname)
  (:import-from #:lake)
  (:import-from #:40ants-lake/utils
                #:get-system-path
                #:get-full-path)
  (:import-from #:40ants-lake/app
                #:app
                #:app-name
                #:app-components
                #:app-target-host
                #:app-revisions-to-keep
                #:app-health-check-url
                #:bin-ready-p
                #:build-app
                #:builder-tract-p
                #:uses-build-lisp-p
                #:*apps*)
  (:import-from #:40ants-lake/release
                #:make-staging)
  (:import-from #:cl-ansi-text
                #:yellow
                #:green
                #:red)
  (:import-from #:40ants-lake/perform
                #:perform)
  (:import-from #:40ants-lake/environment
                #:add-prod-suffix-if-needed
                #:with-environment)
  (:export #:install-release-command
           #:install-release-script-path
           #:*health-check-attempts*
           #:health-check-url-command
           #:health-check-commands
           #:deploy-app))
(in-package #:40ants-lake/commands/to-prod)


(-> install-release-script-path () (values string &optional))
(defun install-release-script-path ()
  "Return the absolute path of the install-release helper shipped in the 40ants-lake checkout.

The helper lives next to the lake sources and is always in sync with the
running code; no host-wide copy in /usr/local/sbin is required."
  (let ((path (system-relative-pathname :40ants-lake "scripts/install-release")))
    (unless (probe-file path)
      (error "install-release helper was not found in the 40ants-lake checkout: ~A"
             path))
    (namestring path)))


(-> install-release-command (string string integer) (values string &optional))
(defun install-release-command (name staging keep)
  "Return the command installing STAGING as a new release of the service NAME.

The helper is the single write entry point into /srv/services: it copies
the revision, runs the smoke test as the service user, atomically flips
`current`, restarts the service and prunes old revisions down to KEEP."
  (format nil "sudo ~A ~A ~A ~A"
          (install-release-script-path)
          name
          staging
          keep))


(defparameter *health-check-attempts* 30
  "How many times the post-deploy health check polls the health-check URL.

The command sleeps one second between attempts, and every curl is bounded
by --max-time 5. A service which never starts listening fails the check in
roughly *HEALTH-CHECK-ATTEMPTS* seconds (up to ~6 seconds per attempt when
connections hang instead of being refused). 30 attempts cover image startups
like Pingvito's SBCL dump which listen only ~5 seconds after `systemctl
restart` returned.")


(-> health-check-url-command (string integer)
    (values string &optional))

(defun health-check-url-command (url attempts)
  "Return a shell command polling URL until it answers 2xx or 3xx.

The command tries ATTEMPTS times with a one second pause between tries;
every curl is bounded by --max-time 5. It exits 0 as soon as the service
answers and exits 1 with a diagnostic on stderr when it never did.

A single curl right after the restart raced the service startup
(pingvito-fu9): for a Type=simple unit `systemctl restart` returns as soon
as the process is forked, so the check failed with connection refused on
healthy deploys whenever the image listened later than the fixed sleep."
  (format nil
          "i=0; while [ $i -lt ~A ]; do code=$(curl -s -o /dev/null --max-time 5 -w '~~{http_code}' ~A); case $code in 2*|3*) exit 0;; esac; i=$((i+1)); sleep 1; done; echo \"Health check: ~A did not answer 2xx/3xx within ~A attempts (last code: $code). The release is already installed and 'current' points to it — roll back if needed.\" >&2; exit 1"
          attempts
          url
          url
          attempts))


(-> health-check-commands (app) (values list &optional))
(defun health-check-commands (app)
  "Return shell commands verifying that the service of APP is alive.

Always includes `systemctl is-active`; when APP-HEALTH-CHECK-URL is set,
also a polling command (see HEALTH-CHECK-URL-COMMAND) which keeps retrying
until the URL answers 2xx/3xx or the attempt budget runs out."
  (append (list (format nil "systemctl is-active ~A" (app-name app)))
          (when (app-health-check-url app)
            (list (health-check-url-command (app-health-check-url app)
                                            *health-check-attempts*)))))


(-> deploy-release (app) (values &optional))
(defun deploy-release (app)
  "Release APP: build it unless bin/ already holds one, assemble a
staging directory and install it as a new release.

When BIN-READY-P is true the existing bin/ is released as-is: a binary
built earlier, manually or by a previous 'lake build', can be deployed
without rebuilding. Run 'lake build' to force a fresh build.

The staging directory is removed after the install; the service is
restarted by the install-release helper itself."
  (if (bin-ready-p)
      (format *error-output*
              (yellow
               "bin/ already contains a build; releasing it as-is (rebuild with 'lake build').~%"))
      (build-app app))
  (let ((staging (make-staging app (uiop:getcwd))))
    (unwind-protect
         (progn
           (lake:sh (install-release-command (app-name app)
                                             (uiop:native-namestring staging)
                                             (app-revisions-to-keep app)))
           ;; The health check polls instead of sleeping: for a Type=simple
           ;; unit `systemctl restart` returns as soon as the process is
           ;; forked, so a fixed sleep raced the image startup (pingvito-fu9).
           (handler-case
               (dolist (command (health-check-commands app))
                 (lake:sh command))
             (error ()
               ;; The helper installed the revision, flipped `current` and
               ;; restarted the service before this point; make the failure
               ;; actionable instead of a bare backtrace.
               (format *error-output*
                       (red "Health check failed: the release was installed and `current` points to it, but the service did not become healthy. To roll back: sudo ln -s releases/<revision> /srv/services/~A/current.tmp && sudo mv -Tf /srv/services/~A/current.tmp /srv/services/~A/current && sudo systemctl restart ~A~%")
                       (app-name app)
                       (app-name app)
                       (app-name app)
                       (app-name app))
               (error "Health check failed for service ~A"
                      (app-name app))))
           (lake:sh (format nil "systemctl show ~A -p NRestarts" (app-name app))))
      (uiop:delete-directory-tree staging :validate t
                                  :if-does-not-exist :ignore))))


(-> deploy-legacy (app) (values &optional))
(defun deploy-legacy (app)
  "Old-style deploy: copy roswell/<name> to roswell/<name>-prod.

Used by projects without build.lisp; the caller restarts the apps via
the restart[prod] target afterwards."
  (let* ((app-name (app-name app))
         (dev-binary-name app-name)
         (prod-binary-name (with-environment (:prod)
                             (add-prod-suffix-if-needed app-name)))
         (dev-binary-path (make-pathname :directory '(:relative "roswell")
                                         :name dev-binary-name))
         (prod-binary-path (make-pathname :directory '(:relative "roswell")
                                          :name prod-binary-name)))
    (when (probe-file dev-binary-path)
      (when (probe-file prod-binary-path)
        (lake:sh (list "rm"
                       (namestring prod-binary-path))))
      (lake:sh (list "cp"
                     "--preserve=all"
                     (namestring dev-binary-path)
                     (namestring prod-binary-path))))))


(-> deploy-app (app) (values (member :release :legacy) &optional))
(defun deploy-app (app)
  "Deploy a single APP and return the deploy mode used.

Apps of the Deploy tract (marked by a build.lisp in the project root,
built via the 40ants-builder library) are installed as /srv/services
releases via the install-release helper; apps without it fall back to
the legacy roswell binary copying. Remote targets are not supported yet."
  (when (app-target-host app)
    (error "Remote deploy is not supported yet"))
  (if (builder-tract-p app (uiop:getcwd))
      (progn (deploy-release app) :release)
      (progn (deploy-legacy app) :legacy)))


(lake:task "to-prod" ()
  "Installs apps as /srv/services releases via install-release helper,
or falls back to moving legacy roswell binaries and restarting apps in
the prod environment."
  (let ((legacy-used nil))
    (loop for app in *apps*
          do (when (eq (deploy-app app) :legacy)
               (setf legacy-used t)))
    (when legacy-used
      (lake:lake :target "restart[prod]"))))
