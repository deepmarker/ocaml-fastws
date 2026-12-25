.PHONY: all autobahn clean

all:
	dune build @install @runtest

# The WebSocket conformance suite, see README.md.
autobahn:
	autobahn/run.sh client
	autobahn/run.sh server

clean:
	dune clean
