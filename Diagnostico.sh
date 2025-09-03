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

# ===== 1️⃣ Compilar Go y crear ZIP CORRECTAMENTE =====
echo "Compilando $GO_FILE para Lambda..."
# COMPILAR COMO BOOTSTRAP (nombre que Lambda espera)
GOOS=linux GOARCH=amd64 go build -o bootstrap $GO_FILE

echo "Generando ZIP $ZIP_FILE..."
# Crear ZIP con el archivo bootstrap (no 'main')
zip -j $ZIP_FILE bootstrap

# Limpiar archivo temporal
rm -f bootstrap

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
        
    # Esperar a que la Lambda esté activa
    echo "Esperando a que Lambda esté activa..."
    aws lambda wait function-updated --function-name $LAMBDA_NAME --region $REGION
    
    # Asegurar configuración correcta para Go
    echo "Configurando runtime para Go..."
    aws lambda update-function-configuration \
        --function-name $LAMBDA_NAME \
        --runtime provided.al2023 \
        --handler bootstrap \
        --region $REGION
    
else
    echo "Creando Lambda $LAMBDA_NAME..."
    aws lambda create-function \
        --function-name $LAMBDA_NAME \
        --runtime provided.al2023 \
        --role $LAMBDA_ROLE \
        --handler bootstrap \
        --zip-file fileb://$ZIP_FILE \
        --region $REGION
        
    # Esperar a que la Lambda esté activa
    echo "Esperando a que Lambda esté activa..."
    aws lambda wait function-active --function-name $LAMBDA_NAME --region $REGION
fi

# ... (el resto de tu script permanece igual)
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

# ===== 5️⃣ Crear integración Lambda =====
# Obtener la integración correctamente (solo el ID, no múltiples valores)
INTEGRATION_ID=$(aws apigatewayv2 get-integrations --api-id $API_ID --region $REGION --query "Items[?IntegrationUri=='$LAMBDA_ARN'].IntegrationId" --output text | head -n 1 | awk '{print $1}')

if [ -z "$INTEGRATION_ID" ] || [ "$INTEGRATION_ID" == "None" ]; then
    echo "Creando integración Lambda..."
    INTEGRATION_ID=$(aws apigatewayv2 create-integration \
        --api-id $API_ID \
        --integration-type AWS_PROXY \
        --integration-uri $LAMBDA_ARN \
        --payload-format-version 2.0 \
        --region $REGION \
        --query "IntegrationId" --output text)
    echo "Integración creada: $INTEGRATION_ID"
else
    echo "Integración Lambda ya existe: $INTEGRATION_ID"
    
    # Actualizar la integración existente para asegurarnos que está correcta
    echo "Actualizando integración existente..."
    aws apigatewayv2 update-integration \
        --api-id $API_ID \
        --integration-id $INTEGRATION_ID \
        --integration-uri $LAMBDA_ARN \
        --region $REGION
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
    echo "Ruta creada: $ROUTE_ID"
else
    echo "Ruta POST $ROUTE ya existe ($ROUTE_ID). Actualizando integración..."
    
    # Verificar el formato correcto del target
    TARGET="integrations/$INTEGRATION_ID"
    echo "Target: $TARGET"
    
    aws apigatewayv2 update-route \
        --api-id $API_ID \
        --route-id $ROUTE_ID \
        --target "$TARGET" \
        --region $REGION
fi

# ===== 7️⃣ Permisos Lambda para API Gateway =====
echo "Configurando permisos Lambda..."
# Eliminar permisos existentes para esta API
STATEMENT_IDS=$(aws lambda get-policy --function-name $LAMBDA_NAME --region $REGION 2>/dev/null | jq -r '.Policy | fromjson | .Statement[] | select(.Principal.Service == "apigateway.amazonaws.com") | .Sid' || echo "")
for SID in $STATEMENT_IDS; do
    echo "Eliminando permiso existente: $SID"
    aws lambda remove-permission --function-name $LAMBDA_NAME --statement-id "$SID" --region $REGION 2>/dev/null || true
done

# Crear nuevo permiso
echo "Creando nuevo permiso..."
aws lambda add-permission \
    --function-name $LAMBDA_NAME \
    --statement-id "apigw-invoke-$(date +%s)" \
    --action "lambda:InvokeFunction" \
    --principal apigateway.amazonaws.com \
    --source-arn "arn:aws:execute-api:${REGION}:${ACCOUNT_ID}:${API_ID}/*/POST${ROUTE}" \
    --region $REGION

# ===== 8️⃣ Manejo de Stage con AutoDeploy =====
echo "Verificando configuración del stage $STAGE_NAME..."

# Obtener información del stage
STAGE_INFO=$(aws apigatewayv2 get-stage --api-id $API_ID --stage-name $STAGE_NAME --region $REGION 2>/dev/null || echo "{}")
AUTO_DEPLOY=$(echo "$STAGE_INFO" | jq -r '.AutoDeploy // false')

if [ "$AUTO_DEPLOY" == "true" ]; then
    echo "✅ Stage $STAGE_NAME tiene AutoDeploy habilitado."
    echo "No es necesario crear deployment manualmente - los cambios se despliegan automáticamente."
else
    echo "Stage $STAGE_NAME no tiene AutoDeploy. Creando deployment..."
    DEPLOYMENT_ID=$(aws apigatewayv2 create-deployment \
        --api-id $API_ID \
        --region $REGION \
        --query "DeploymentId" \
        --output text)
    
    echo "Actualizando stage con nuevo deployment..."
    aws apigatewayv2 update-stage \
        --api-id $API_ID \
        --stage-name $STAGE_NAME \
        --deployment-id $DEPLOYMENT_ID \
        --region $REGION
fi

# ===== 9️⃣ URL pública =====
API_URL=$(aws apigatewayv2 get-api --api-id $API_ID --region $REGION --query "ApiEndpoint" --output text)
echo "======================================="
echo "✅ Deploy completado correctamente"
echo "URL pública: ${API_URL}/${STAGE_NAME}${ROUTE}"
echo "Puedes probar con:"
echo "curl -X POST ${API_URL}/${STAGE_NAME}${ROUTE} -H 'Content-Type: application/json' -d '{\"error\":true}'"
echo "======================================="

# ===== 🔍 DIAGNÓSTICO =====
echo "=== EJECUTANDO DIAGNÓSTICO ==="

# Verificar Lambda
echo "1. Estado Lambda:"
aws lambda get-function --function-name $LAMBDA_NAME --region $REGION --query "Configuration.[FunctionName, Runtime, Handler, State]" --output table

# Probar Lambda
echo "2. Probando Lambda:"
aws lambda invoke --function-name $LAMBDA_NAME --payload '{"error":true}' /tmp/test_output.txt --region $REGION
echo "Resultado: $(cat /tmp/test_output.txt)"

echo "======================================="