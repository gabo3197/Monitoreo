#!/bin/bash
set -e

# ===== CONFIG =====
REGION="us-east-1"
ACCOUNT_ID="211125369213"
LAMBDA_NAME="decision-fn"
API_NAME="decision-api"
ROUTE="/decision"
TABLE_NAME="minute_agg"
STAGE_NAME="prod"
GO_FILE="main.go"   # Tu código Go
ZIP_FILE="function.zip"
LAMBDA_ROLE="arn:aws:iam::${ACCOUNT_ID}:role/lambda-decision-role"

echo "🚀 Iniciando despliegue completo..."

# ===== 0️⃣ Crear tabla DynamoDB si no existe =====
EXISTS=$(aws dynamodb list-tables --region $REGION --query "TableNames" --output text | grep $TABLE_NAME || true)
if [ -z "$EXISTS" ]; then
    echo "Tabla $TABLE_NAME no existe. Creando..."
    aws dynamodb create-table \
        --table-name $TABLE_NAME \
        --attribute-definitions AttributeName=pk,AttributeType=S \
        --key-schema AttributeName=pk,KeyType=HASH \
        --billing-mode PAY_PER_REQUEST \
        --region $REGION
    aws dynamodb wait table-exists --table-name $TABLE_NAME --region $REGION
else
    echo "Tabla $TABLE_NAME ya existe."
fi

# ===== 1️⃣ Compilar Go y crear ZIP =====
echo "Compilando $GO_FILE para Lambda..."
GOOS=linux GOARCH=amd64 go build -o main $GO_FILE
echo "Generando ZIP $ZIP_FILE..."
zip -j $ZIP_FILE main

# ===== 2️⃣ Lambda ARN =====
LAMBDA_ARN="arn:aws:lambda:${REGION}:${ACCOUNT_ID}:function:${LAMBDA_NAME}"
echo "Lambda ARN: $LAMBDA_ARN"

# ===== 3️⃣ Crear o actualizar Lambda =====
if aws lambda get-function --function-name $LAMBDA_NAME --region $REGION >/dev/null 2>&1; then
    echo "Lambda $LAMBDA_NAME existe. Actualizando código..."
    aws lambda update-function-code \
        --function-name $LAMBDA_NAME \
        --zip-file fileb://$ZIP_FILE \
        --region $REGION
else
    echo "Creando Lambda $LAMBDA_NAME..."
    aws lambda create-function \
        --function-name $LAMBDA_NAME \
        --runtime provided.al2 \
        --role $LAMBDA_ROLE \
        --handler bootstrap \
        --zip-file fileb://$ZIP_FILE \
        --region $REGION
fi

# ===== 4️⃣ Crear API HTTP si no existe =====
API_ID=$(aws apigatewayv2 get-apis --region $REGION --query "Items[?Name=='$API_NAME'].ApiId" --output text)
if [ -z "$API_ID" ] || [ "$API_ID" == "None" ]; then
    echo "API '$API_NAME' no existe. Creando..."
    API_ID=$(aws apigatewayv2 create-api \
        --name $API_NAME \
        --protocol-type HTTP \
        --region $REGION \
        --query "ApiId" \
        --output text)
else
    echo "API '$API_NAME' ya existe: $API_ID"
fi


# ===== 6️⃣ Ruta POST /decision =====
ROUTE_ID=$(aws apigatewayv2 get-routes --api-id $API_ID --region $REGION --query "Items[?RouteKey=='POST $ROUTE'].RouteId" --output text)
if [ -z "$ROUTE_ID" ] || [ "$ROUTE_ID" == "None" ]; then
    echo "Creando ruta POST $ROUTE..."
    ROUTE_ID=$(aws apigatewayv2 create-route \
        --api-id $API_ID \
        --route-key "POST $ROUTE" \
        --target "integrations/$INTEGRATION_ID" \
        --region $REGION \
        --query "RouteId" --output text)
else
    echo "Ruta POST $ROUTE ya existe. Actualizando..."
    aws apigatewayv2 update-route \
        --api-id $API_ID \
        --route-id $ROUTE_ID \
        --target "integrations/$INTEGRATION_ID" \
        --region $REGION
fi

# ===== 7️⃣ Permisos Lambda para API Gateway =====
aws lambda add-permission \
    --function-name $LAMBDA_NAME \
    --statement-id "apigw-invoke-$API_ID" \
    --action "lambda:InvokeFunction" \
    --principal apigateway.amazonaws.com \
    --source-arn "arn:aws:execute-api:${REGION}:${ACCOUNT_ID}:${API_ID}/*/*" \
    --region $REGION 2>/dev/null || echo "Permiso ya otorgado."

# ===== 8️⃣ Deployment y Stage =====
DEPLOYMENT_ID=$(aws apigatewayv2 create-deployment --api-id $API_ID --region $REGION --query "DeploymentId" --output text)
STAGE_EXISTS=$(aws apigatewayv2 get-stages --api-id $API_ID --region $REGION --query "Items[?StageName=='$STAGE_NAME'].StageName" --output text)
if [ "$STAGE_EXISTS" == "$STAGE_NAME" ]; then
    echo "Stage $STAGE_NAME existe. Actualizando deployment..."
    aws apigatewayv2 update-stage --api-id $API_ID --stage-name $STAGE_NAME --deployment-id $DEPLOYMENT_ID --region $REGION
else
    echo "Creando stage $STAGE_NAME..."
    aws apigatewayv2 create-stage --api-id $API_ID --stage-name $STAGE_NAME --deployment-id $DEPLOYMENT_ID --region $REGION
fi

# ===== 9️⃣ URL pública =====
API_URL=$(aws apigatewayv2 get-apis --region $REGION --query "Items[?ApiId=='$API_ID'].ApiEndpoint" --output text)
echo "======================================="
echo "✅ Deploy completado correctamente"
echo "URL pública: ${API_URL}${ROUTE}"
echo "Puedes probar con:"
echo "curl -X POST ${API_URL}${ROUTE} -H 'Content-Type: application/json' -d '{\"error\":true}'"
echo "======================================="

# ===== 🔟 Prueba automática =====
HTTP_RESPONSE=$(curl -s -o /dev/null -w "%{http_code}" -X POST "${API_URL}${ROUTE}" -H "Content-Type: application/json" -d '{"error":true}')
echo "Respuesta HTTP: $HTTP_RESPONSE"
