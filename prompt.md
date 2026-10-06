I need a small tool to move TMS loads through status transitions by calling an Azure APIM endpoint (non-prod). Build it as a Python CLI script (use `requests`).

## Endpoint
POST https://apim-tms-non-prod.azure-api.net/v1/Post/dp%2Finteractive%2FtransportLoadUpdates%2Fv1

Keep the `%2F` encoding in the path exactly as written. Do not let the HTTP library decode or re-encode it.

## Headers
- Content-Type: application/json
- Ocp-Apim-Subscription-Key: read from env var `TMS_APIM_KEY` (never hardcode it)

## Payloads (use exactly as given; note that Open and Planned are JSON ARRAYS, while Tendered and Tender Accepted are single OBJECTS)

### 1. Open (LoadReturnToOpen)
[
  {
    "documentActionCode": "CHANGE_BY_REFRESH",
    "transportLoadUpdateId": "{{loadId}}",
    "updateTypeCode": "LoadReturnToOpen",
    "loadReturnToOpen": [
      {
        "transportLoadId": "{{loadId}}",
        "planId": "{{planId}}"
      }
    ]
  }
]

### 2. Planned (SetLoadToPlanned)
[
  {
    "documentActionCode": "CHANGE_BY_REFRESH",
    "transportLoadUpdateId": "{{loadId}}",
    "updateTypeCode": "SetLoadToPlanned",
    "setLoadToPlanned": {
      "transportLoadId": [
        "{{loadId}}"
      ],
      "autoTenderLoad": false
    }
  }
]

### 3. Tendered (Tender)
{
  "documentActionCode": "CHANGE_BY_REFRESH",
  "transportLoadUpdateId": "{{loadId}}",
  "updateTypeCode": "Tender",
  "tenderMaintain": {
    "autoAcceptControlCode": "AUTOACCEPTCTRL_NULL",
    "loadTenderData": {
      "transportLoadId": "{{loadId}}"
    }
  }
}

### 4. Tender Accepted (TenderAccept)
{
  "documentActionCode": "CHANGE_BY_REFRESH",
  "transportLoadUpdateId": "{{loadId}}",
  "updateTypeCode": "TenderAccept",
  "tenderMaintain": {
    "loadTenderData": {
      "transportLoadId": "{{loadId}}",
      "carrierId": "{{carrierId}}",
      "tenderAcceptedBy": "EDI"
    }
  }
}

## Requirements
- CLI usage: `python tms_load.py <action> --load-id X [--plan-id Y] [--carrier-id Z]`
  - actions: `open`, `planned`, `tendered`, `accepted`, plus `all`, which runs open → planned → tendered → accepted in order and stops on the first failure
  - `--plan-id` is required for `open`; `--carrier-id` is required for `accepted`
- Store payload templates as Python dicts/lists in the script and substitute the placeholders. Don't do string templating on raw JSON.
- `--dry-run` flag: print the URL, headers (key masked), and the final JSON body without sending
- Print the status code and the full raw response body verbatim. Do not summarize or truncate error text.
- Non-2xx response → non-zero exit code
- Include a short README section at the top of the file with example commands