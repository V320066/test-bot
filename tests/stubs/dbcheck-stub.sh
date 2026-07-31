#!/bin/sh
# Stand-in for "java -cp <cp> DbCheck <url> <user> <table> <column> <id>..."
# used by the test suite. Reads the password line from stdin like the real
# class, then reports every id ENDING IN 7 as FOUND and the rest MISSING -
# a deterministic rule the tests can assert against.
read -r _password
shift 7
for id in "$@"; do
    case "$id" in
        *7) echo "FOUND   $id" ;;
        *)  echo "MISSING $id" ;;
    esac
done
exit 0
