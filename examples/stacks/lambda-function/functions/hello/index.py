import json
import logging
import os

logger = logging.getLogger()
logger.setLevel(logging.INFO)


def handler(event, context):
    logger.info("Received event: %s", json.dumps(event))
    return {
        "statusCode": 200,
        "body": json.dumps({
            "message": "Hello from Lambda",
            "environment": os.environ.get("ENVIRONMENT"),
            "requestId": context.aws_request_id,
        }),
    }
