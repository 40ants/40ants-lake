(defpackage #:40ants-lake-tests/to-prod
  (:use #:cl #:rove)
  (:import-from #:40ants-lake/app
                #:app)
  (:import-from #:40ants-lake/commands/to-prod))
(in-package #:40ants-lake-tests/to-prod)


(deftest install-release-command-format
  (let ((script-path (40ants-lake/commands/to-prod:install-release-script-path)))
    (ok (probe-file script-path)
        "install-release helper ships with the checkout")
    (ok (string= (format nil "sudo ~A pingvito /tmp/staging-123 5"
                         script-path)
                 (40ants-lake/commands/to-prod:install-release-command
                  "pingvito" "/tmp/staging-123" 5))
        "command invokes the helper via sudo using the checkout path")))


(deftest health-check-url-command-format
  (let ((command (40ants-lake/commands/to-prod:health-check-url-command
                  "http://127.0.0.1:8081/" 30)))
    (ok (search "while [ $i -lt 30 ]" command)
        "polls the configured number of attempts")
    (ok (search "curl -s -o /dev/null --max-time 5" command)
        "every attempt is bounded by --max-time 5")
    (ok (search "case $code in 2*|3*) exit 0;; esac" command)
        "2xx and 3xx answers count as ready")
    (ok (search "exit 1" command)
        "fails when the service never became ready")
    (ok (search "roll back if needed" command)
        "diagnostic explains that the release is already installed")))


(deftest health-check-url-command-keeps-retrying
  ;; Port 1 refuses connections instantly, so the command runs through the
  ;; whole attempt budget: with 2 attempts it must not exit before ~2 seconds.
  (let* ((command (40ants-lake/commands/to-prod:health-check-url-command
                   "http://127.0.0.1:1/" 2))
         (started-at (get-internal-real-time))
         (exit-code (nth-value 2
                      (uiop:run-program command
                                        :output '(:string :stripped t)
                                        :error-output '(:string :stripped t)
                                        :ignore-error-status t))))
    (ok (/= exit-code 0)
        "fails when the service never answers")
    (ok (>= (/ (- (get-internal-real-time) started-at)
              internal-time-units-per-second)
            2)
        "retries for the whole attempt budget instead of failing on the first try")))


(deftest health-check-commands-with-url
  (let ((commands (40ants-lake/commands/to-prod:health-check-commands
                   (40ants-lake/app:app "pingvito"
                                        :health-check-url "http://127.0.0.1:8081/"))))
    (ok (equal (list "systemctl is-active pingvito")
               (butlast commands))
        "systemd unit liveness is still checked first")
    (ok (search "while [ $i -lt 30 ]" (first (last commands)))
        "the URL is polled instead of a single-shot curl")
    (ok (search "http://127.0.0.1:8081/" (first (last commands)))
        "the configured URL is polled")))


(deftest health-check-commands-without-url
  (ok (equal (list "systemctl is-active pingvito")
             (40ants-lake/commands/to-prod:health-check-commands
              (40ants-lake/app:app "pingvito")))))


(deftest remote-deploy-unsupported
  (signals (40ants-lake/commands/to-prod:deploy-app
            (40ants-lake/app:app "foo" :target-host "dev3"))
    'error))
