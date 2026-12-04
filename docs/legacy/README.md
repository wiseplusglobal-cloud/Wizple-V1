# Legacy reference (not source of truth)

`openai_prompt_v0.txt` is the extraction prompt recovered from the Make blueprint
(`Integration_Telegram_Bot_blueprint.json`, still in progress at export). Use it to build the
`transaction_extract_v1` DeepSeek prompt and regression fixtures. Do not port the Make flow.

Known legacy weaknesses to avoid: yes/no applied to the "latest pending" item; empty settlement branch;
no reply on `needs_clarification`; model-resolved dates and decimal amounts; silent NGN default;
model-supplied settlement status; Telegram ID used as the identity.
