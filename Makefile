.PHONY: all autobahn clean fuzz

all:
	dune build @install @runtest

# The WebSocket conformance suite, see README.md.
autobahn:
	autobahn/run.sh client
	autobahn/run.sh server

# Inputs that make it fail, see README.md.
fuzz:
	fuzz/run.sh

clean:
	dune clean
