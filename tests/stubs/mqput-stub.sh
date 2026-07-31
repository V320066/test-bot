#!/bin/sh
# Stand-in for "java -cp <cp> MqPut <qmgr> <host> <port> <channel> <ccsid> <user> <queue> <payload>"
# used by the test suite. Behaves like the real putter's contract:
#   - queue FAIL.QUEUE -> MQ-style error on stderr, exit 2
#   - otherwise        -> "OK <hex msgid>" on stdout, exit 0
# If MQPUT_LOG is set, appends "<qmgr>|<queue>|<payload>" per call.
qmgr=$4
queue=${10}
payload=${11}

if [ -n "$MQPUT_LOG" ]; then
    printf '%s|%s|%s\n' "$qmgr" "$queue" "$payload" >> "$MQPUT_LOG"
fi

if [ ! -f "$payload" ]; then
    echo "MqPut FAILED: payload file is empty or missing: $payload" >&2
    exit 2
fi

if [ "$queue" = "FAIL.QUEUE" ]; then
    echo "MqPut FAILED: com.ibm.mq.MQException: MQJE001: completion code 2, reason 2085" >&2
    exit 2
fi

echo "OK 414d5120534341474641414b45303031"
exit 0
