(lang dune 3.17)

(name fastws)

(generate_opam_files true)

(source
 (github deepmarker/ocaml-fastws))

(authors "Vincent Bernardoff <vb@luminar.eu.org>")

(maintainers "Vincent Bernardoff <vb@luminar.eu.org>")

(license ISC)

(documentation https://deepmarker.github.io/fastws)

; Keep in sync with fastws-async.opam.template until the TLS close fix is released.
(pin
 (url "git+https://github.com/vbmithr/async-uri.git#b1faee3824a4a1438c00950a6c1b75ae284829ad")
 (package
  (name async-uri)
  (version 0.6.0+git.b1faee3)))

(package
 (name fastws)
 (synopsis "Fast websocket library")
 (depends
  (ocaml
   (>= 4.14))
  sexplib
  ppx_sexp_conv
  faraday
  bigstringaf
  (alcotest :with-test))
 (tags
  (websocket async)))

(package
 (name fastws-async)
 (synopsis "Fast websocket library - Async client and server")
 (depends
  ocaml
  (fastws
   (= :version))
  digestif
  (base64
   (>= 3.0.0))
  conf-zlib
  uri-sexp
  core
  core_unix
  async
  logs
  (async-uri
   (> 0.6.0))
  ppx_jane
  (alcotest :with-test)
  (alcotest-async :with-test)
  (logs-async-reporter :with-test)))

(package
 (name fastws-async-bin)
 (synopsis "Fastws utilities")
 (depends
  ocaml
  core_unix
  logs-async
  logs-async-reporter
  (fastws-async
   (= :version))))
