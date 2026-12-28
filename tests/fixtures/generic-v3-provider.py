"""Deterministic third-party JSONL fixture, not a production provider."""
import json
import os
import sys
import time

if os.environ.get('BLISS_TEST_EXPECT_SECRET') == '1' and os.environ.get('BLISS_TEST_PRIVATE_VALUE') != 'private-value':
    sys.exit(4)

selected = []
for line in sys.stdin:
    request = json.loads(line)
    kind = request['type']
    if kind == 'describe':
        response = {'type':'manifest', 'spi_version':3, 'protocol':'bliss-guidance-jsonl-v3',
            'provider_id':'third-party-native', 'provider_version':'test', 'capabilities':[],
            'channels':[{'channel':'personal_rating', 'scopes':['global'],
                'supported_host_policies':['bounded_influence', 'target_share']}]}
    elif kind == 'prepare':
        selected = request.get('selected_channels', [])
        response = {'type':'prepared', 'provider_id':'third-party-native', 'snapshot_id':'fixture', 'diagnostics':{}}
    elif kind == 'score':
        time.sleep(float(os.environ.get('BLISS_TEST_SCORE_DELAY', '0')))
        response = {'type':'scores', 'provider_id':'third-party-native', 'request_id':request['request_id'],
            'diagnostics':{}, 'signals':[
                {'candidate_id':candidate['candidate_id'], 'channel':'personal_rating', 'scope':'global',
                 'score':1 if candidate['candidate_id'] == 'track-match' else 0, 'confidence':1,
                 'explanations':[{'message_key':'rating.observed', 'parameters':{
                     'stars':4, 'host_weight': selected[0]['weight'] if selected else None}}]}
                for candidate in request['candidates']]}
    elif kind == 'close':
        response = {'type':'closed', 'provider_id':'third-party-native'}
    else:
        raise ValueError(kind)
    print(json.dumps(response), flush=True)
    if kind == 'close':
        break
