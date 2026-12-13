import json
import os


def handler(event, context):
    return {
        "statusCode": 200,
        "body": json.dumps({"message": "hello", "environment": os.environ.get("ENVIRONMENT")}),
    }
