Azure Logic App action MaxDlvryTSP is failing with this exact error, verbatim:

InvalidTemplate. Unable to process template language expressions in action 'MaxDlvryTSP' inputs at line '0' and column '0': 'In function 'addHours', the value provided for date time string '2026-14-09T06:00:00' was not valid. The datetime string must match ISO 8601 format.'.

Context. The workflow builds a fixed-width legacy TMS payload wrapped in XML and does datetime math on fields pulled out of it. Preceding actions MinPullTSP and Set LegacyDataRecFields both succeeded; MaxDlvryTSP is the first failure, and the downstream Set LegacyDataRecFields MaxDlvryTsp is skipped.

Root cause I believe is a date format ordering mismatch. The 14-char timestamps in the payload are YYYYDDMMHHMMSS - year, DAY, MONTH - not YYYYMMDD. The Logic App expression is slicing them and reassembling as YYYY-MM-DD, so day 14 lands in the month position and produces the invalid 2026-14-09.

Evidence from the failing payload: pickup timestamps are 20260509120000 (twice), delivery timestamps are 20261409060000 and 20261409060100, and a standalone field reads P20260509100000. Parsed as YYYYDDMM those are pickup Sept 5 2026 and delivery Sept 14 2026, exactly 9 days apart, which matches the intended business rule. Parsed as YYYYMMDD the delivery month is 14, which is impossible.

Full failing payload:

<?xml version="1.0" encoding="UTF-8"?><LegacyData><PCSHeader><SenderID>SSM</SenderID><DestinationID>ITM</DestinationID><Action>MODIFY</Action></PCSHeader><Data>0950002220011899595000222 FCL FCL      30500    20260509120000202605091200002026140906000020261409060100001001041184     PTNNNNNN001                                          N                    P20260509100000N    1FCDTT-DRY               S1390B5B07001025000020.000000141139SBBV07002001600001.000000141139JB5B07003001600001.000000141139MB5B07004002900002.000000141         000000000000.00000000</Data></LegacyData>

What I want you to do:

1. Confirm or refute my root cause reading before changing anything. Show me which character offsets the expression is slicing and how it reassembles them.

2. Tell me which side is authoritative - is the legacy payload genuinely YYYYDDMM and the Logic App expression wrong, or is the payload being generated wrong upstream and the Logic App is correct. Check whether the successful MinPullTSP action slices the same fields and, if so, why it did not fail. That comparison should settle it.

3. If the fix belongs in the Logic App, give me the corrected expression. It must parse YYYYDDMM explicitly, build a valid ISO 8601 string, then call addHours. Do not do string arithmetic on the digits - convert to a real date, do the math, convert back.

4. Handle the reverse direction too. When writing values back into the fixed-width record they must be re-formatted as YYYYDDMM. Show me both the read and write expressions.

5. Fixed-width layout must be preserved exactly. Byte length of the record must be identical before and after. Locate date fields by character offset, not by regex on the value, since the same digit patterns appear elsewhere in the record.

6. Give me a test case that would have caught this: a date where day and month are both greater than 12 is impossible, so use a day above 12 with a low month - for example day 25 month 3 must render as 20262503 and must not render as 20260325.

Ask me for the MaxDlvryTSP action definition from Code view before writing the fix, since I have not given you the current expression., dont edit whole payload format