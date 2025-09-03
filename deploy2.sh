#!/bin/bash
set -e

# ================= CONFIG =================
REGION="us-east-1"
ACCOUNT_ID="211125369213"
LAMBDA_NAME="decision-fn"
API_NAME="decision-api"
ROUTE="/decision"
STAGE_NAME="prod"
GO_FILE="main.go"
ZIP_FILE="bootstrap.zip"
LAMBDA_ROLE="arn:aws:iam::${ACCOUNT_ID}:role/lambda-decision-role"
S3_BUCKET="mi-bucket-lambda" # Cambia por tu bucket
S3_KEY="bootstrap.zip"

echo "🚀 Iniciando despliegue Lambda $LAMBDA_NAME..."

# ===== 1️⃣ Compilar Go =====
echo "Compilando $GO_FILE para Linux..."
GOOS=linux GOARCH=amd64 go build -o bootstrap $GO_FILE

# ===== 2️⃣ Crear ZIP =====
echo "Generando ZIP $ZIP_FILE..."
zip -j $ZIP_FILE bootstrap

# ===== 3️⃣ Subir a S3 =====
echo "Subiendo ZIP a S3..."
aws s3 cp $ZIP_FILE s3://$S3_BUCKET/$S3_KEY --region $REGION

# ===== 4️⃣ Crear o actualizar Lambda =====
if aws lambda get-function --function-name $LAMBDA_NAME --region $REGION >/dev/null 2>&1; then
    echo "Lambda existe. Actualizando código desde S3..."
    aws lambda update-function-code \
        --function-name $LAMBDA_NAME \
        --s3-bucket $S3_BUCKET \
        --s3-key $S3_KEY \
        --region $REGION
else
    echo "Lambda no existe. Creando..."
    aws lambda create-function \
        --function-name $LAMBDA_NAME \
        --runtime provided.al2 \
        --role $LAMBDA_ROLE \
        --handler bootstrap \
        --code S3Bucket=$S3_BUCKET,S3Key=$S3_KEY \
        --region $REGION
fi

# ===== 5️⃣ Esperar a que la Lambda esté activa =====
echo "Esperando a que Lambda esté activa..."
aws lambda wait function-active --function-name $LAMBDA_NAME --region $REGION

# ===== 6️⃣ Mostrar estado y prueba =====
echo "✅ Lambda desplegada correctamente."
aws lambda get-function --function-name $LAMBDA_NAME --region $REGION --query "Configuration.[FunctionName, Runtime, Handler, State]" --output table

echo "Probando Lambda con payload {'error':true}..."
aws lambda invoke \
  --function-name $LAMBDA_NAME \
  --payload '{"error":true}' \
  /tmp/test_output.txt \
  --region $REGION
echo "Resultado: $(cat /tmp/test_output.txt)"

# ===== 7️⃣ Limpiar =====
rm -f bootstrap $ZIP_FILE

echo "==================================="
echo "Despliegue finalizado."
