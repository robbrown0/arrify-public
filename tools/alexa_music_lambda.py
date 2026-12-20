#!/usr/bin/env python3
"""Render the small, reviewable Lambda stack. Does not deploy or change AWS."""
import argparse
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def template(include_budget=True, *, standby=False):
    code = (ROOT / 'app/alexa_music_adapter.py').read_text()
    result = {
        'AWSTemplateFormatVersion': '2010-09-09',
        'Description': 'Arrify Music: thin Alexa adapter; media and personal libraries remain on Arrify.',
        'Parameters': {
            'SkillId': {'Type': 'String', 'AllowedPattern': r'amzn1\.ask\.skill\.[A-Za-z0-9-]{8,128}'},
            'PublisherEndpoint': {'Type': 'String', 'AllowedPattern': r'https://[A-Za-z0-9.-]+/api/v1/alexa/music'},
            'AllowedServerOrigins': {'Type': 'String', 'Default': '[]', 'MaxLength': 4096,
                                     'Description': 'JSON list of additional operator-owned HTTPS origins, such as a demo server. Never a wildcard.'},
            'RelaySecret': {'Type': 'String', 'NoEcho': True, 'MinLength': 43, 'MaxLength': 128,
                            'AllowedPattern': '[A-Za-z0-9_-]+'},
            'AlertEmail': {'Type': 'String', 'NoEcho': True, 'AllowedPattern': r'[^\s@]+@[^\s@]+\.[^\s@]+'},
        },
        'Resources': {
            'Logs': {'Type': 'AWS::Logs::LogGroup', 'Properties': {
                'LogGroupName': {'Fn::Sub': '/aws/lambda/${AWS::StackName}-adapter'}, 'RetentionInDays': 7}},
            'Role': {'Type': 'AWS::IAM::Role', 'Properties': {
                'AssumeRolePolicyDocument': {'Version': '2012-10-17', 'Statement': [{
                    'Effect': 'Allow', 'Principal': {'Service': 'lambda.amazonaws.com'}, 'Action': 'sts:AssumeRole'}]},
                'Policies': [{'PolicyName': 'WriteOwnLogs', 'PolicyDocument': {
                    'Version': '2012-10-17', 'Statement': [{'Effect': 'Allow',
                        'Action': ['logs:CreateLogStream', 'logs:PutLogEvents'],
                        'Resource': {'Fn::GetAtt': ['Logs', 'Arn']}}]}}]}},
            'Adapter': {'Type': 'AWS::Lambda::Function', 'Properties': {
                'FunctionName': {'Fn::Sub': '${AWS::StackName}-adapter'},
                'Description': 'Native Alexa Music request relay. No media hosting.',
                'Runtime': 'python3.13', 'Handler': 'index.handler', 'Architectures': ['arm64'],
                'MemorySize': 128, 'Timeout': 4, 'ReservedConcurrentExecutions': 0 if standby else 2,
                'Role': {'Fn::GetAtt': ['Role', 'Arn']}, 'Code': {'ZipFile': code},
                'Environment': {'Variables': {'ARRIFY_MUSIC_ENDPOINT': {'Ref': 'PublisherEndpoint'},
                                             'ARRIFY_MUSIC_ALLOWED_SERVERS': {'Ref': 'AllowedServerOrigins'},
                                             'ARRIFY_MUSIC_RELAY_SECRET': {'Ref': 'RelaySecret'}}},
                'Tags': [{'Key': 'Application', 'Value': 'Arrify Music'}]}},
            'AlexaInvoke': {'Type': 'AWS::Lambda::Permission', 'Properties': {
                'FunctionName': {'Ref': 'Adapter'}, 'Action': 'lambda:InvokeFunction',
                'Principal': 'alexa-appkit.amazon.com', 'EventSourceToken': {'Ref': 'SkillId'}}},
            'CostAlert': {'Type': 'AWS::Budgets::Budget', 'Properties': {
                'Budget': {'BudgetName': 'Arrify Music monthly alert', 'BudgetType': 'COST',
                    'TimeUnit': 'MONTHLY', 'BudgetLimit': {'Amount': 5, 'Unit': 'USD'},
                    'CostTypes': {'IncludeCredit': True, 'IncludeRefund': True, 'IncludeTax': True,
                                  'IncludeSupport': True, 'IncludeSubscription': True}},
                'NotificationsWithSubscribers': [{
                    'Notification': {'NotificationType': 'ACTUAL', 'ComparisonOperator': 'GREATER_THAN',
                        'ThresholdType': 'ABSOLUTE_VALUE', 'Threshold': 4},
                    'Subscribers': [{'SubscriptionType': 'EMAIL', 'Address': {'Ref': 'AlertEmail'}}]}]}},
        },
        'Outputs': {'EndpointArn': {'Value': {'Fn::GetAtt': ['Adapter', 'Arn']}}},
    }
    if not include_budget:
        del result['Resources']['CostAlert']
        del result['Parameters']['AlertEmail']
    return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--existing-account-budget', action='store_true',
                        help='Use an already configured account/organization budget; do not create a duplicate.')
    parser.add_argument('--standby', action='store_true',
                        help='Render the adapter disabled with zero concurrency for initial setup and qualification.')
    args = parser.parse_args()
    args.output.write_text(json.dumps(template(not args.existing_account_budget, standby=args.standby), indent=2) + '\n')
    print('Rendered native Alexa Music adapter stack; no AWS resources changed.')
