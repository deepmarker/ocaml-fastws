(lang dune 3.17)

(name fastws)

(generate_opam_files true)

(source
 (github deepmarker/ocaml-fastws))

(authors "Vincent Bernardoff <vb@luminar.eu.org>")

(maintainers "Vincent Bernardoff <vb@luminar.eu.org>")

(license ISC)

(documentation https://deepmarker.github.io/fastws)

(package
 (name fastws)
 (synopsis "Fast websocket library")
 (depends
  ocaml
  sexplib
  ppx_sexp_conv
  faraday
  httpun-types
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
  httpun
  digestif
  base64
  camlzip
  uri-sexp
  core
  core_unix
  async
  logs
  async-uri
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
  ppx_jane
  (fastws-async
   (= :version))))
