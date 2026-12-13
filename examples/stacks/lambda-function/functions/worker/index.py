import json
import logging
import os

logger = logging.getLogger()
logger.setLevel(logging.INFO)


def handler(event, context):
    """Example second function: processes a list of items from the event."""
    items = event.get("items", [])
    logger.info("Processing %d items", len(items))
    results = [{"item": item, "ok": True} for item in items]
    return {
        "environment": os.environ.get("ENVIRONMENT"),
        "processed": len(results),
        "results": results,
    }
