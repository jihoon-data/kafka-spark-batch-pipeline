import datetime
import json
import random
import time

for i in range(5):
    event = {
        "tx_id": i + 1,
        "merchant_id": random.randint(1, 3),
        "amount": random.choice([5000, 12000, 30000]),
        "approved_at": datetime.datetime.now().isoformat(),
    }
    print(json.dumps(event), flush=True)
    time.sleep(1)