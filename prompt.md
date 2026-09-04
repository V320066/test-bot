I have a fixed-width legacy TMS payload wrapped in XML: <?xml version 1.0 encoding UTF-8?><LegacyData><PCSHeader><SenderID>SSM</SenderID><DestinationID>ITM</DestinationID><Action>ADD</Action></PCSHeader><Data> ... </Data></LegacyData>

Inside the Data block there is a run of four 14-char datetime stamps in YYYYDDMMHHMMSS format - note this is YEAR, DAY, MONTH, not the usual YYYYMMDD. Example from a real payload: 20260608100000 20260608100000 20260608040000 20260608040000 which parses as day 06, month 08.

Meaning of those four: the first two are the PICKUP date/time (earliest and latest window), the next two are the DELIVERY date/time (earliest and latest window). Separately, further along in the record there is a standalone 8-char date, also YYYYDDMM (example 20260608), which must always match the pickup date.

I need a script or helper that generates these payloads for two test scenarios, both using the exact same payload structure and column positions - only the date values change:

SCENARIO 1 - Pickup/Delivery date and time change:
- Both pickup datetimes set to today's date
- Both delivery datetimes set to today + 9 days
- The standalone 8-char date set to the pickup date, formatted YYYYDDMM

SCENARIO 2 - Pull date change:
- Only the first two datetimes (the pickup pair) are modified
- Delivery datetimes stay as they are
- The standalone 8-char date still tracks the pickup date

Requirements:
- All date formatting and parsing must use YYYYDDMM ordering. Do not assume YYYYMMDD anywhere. Add a unit test that proves a date like day 25 month 12 renders as 20262512 and not 20261225.
- Day-plus-9 arithmetic must be done on a real date object with correct month and year rollover, then formatted back to YYYYDDMM. Do not do string math on the digits.
- Fixed-width layout must be preserved exactly - do not shift, pad, or trim any other characters. Byte length of the record must be identical before and after.
- Locate the date fields by character offset, not by regex search on the value, since the same digit patterns appear elsewhere in the record.
- Make the time-of-day component configurable per scenario, defaulting to what is already in the record.
- Make the day offset configurable, defaulting to 9 for delivery.
- Print the before and after record side by side so I can diff the changed positions.

Ask me for the full raw payload before writing code so you can confirm the exact character offsets of all five date fields.in prompt.md