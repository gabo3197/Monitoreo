package main

import (
	"context"
	"encoding/json"
	"fmt"
	"time"

	"github.com/aws/aws-lambda-go/events"
	"github.com/aws/aws-lambda-go/lambda"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
)

// ---------------- Variables globales ----------------
var ddb *dynamodb.Client
var tableName = "minute_agg"

// ---------------- Estructuras ----------------
type Request struct {
	Error bool `json:"error"`
}

type Response struct {
	Message string `json:"message"`
	Error   string `json:"error,omitempty"`
}

// ---------------- Handler ----------------
func handler(ctx context.Context, req events.APIGatewayProxyRequest) (events.APIGatewayProxyResponse, error) {

	if ddb == nil {
		fmt.Println("ERROR: DynamoDB no inicializado")
		respBody, _ := json.Marshal(Response{
			Message: "Error interno",
			Error:   "DynamoDB no inicializado",
		})
		return events.APIGatewayProxyResponse{StatusCode: 500, Body: string(respBody)}, nil
	}

	// Parsear request
	var body Request
	if err := json.Unmarshal([]byte(req.Body), &body); err != nil {
		fmt.Println("Error parsing request:", err)
		respBody, _ := json.Marshal(Response{
			Message: "Solicitud inválida",
			Error:   err.Error(),
		})
		return events.APIGatewayProxyResponse{StatusCode: 400, Body: string(respBody)}, nil
	}

	now := time.Now().UTC()
	currentKey := fmt.Sprintf("error-%04d%02d%02d%02d%02d",
		now.Year(), now.Month(), now.Day(), now.Hour(), now.Minute())

	// Incrementar contador si error=true
	if body.Error {
		_, err := ddb.UpdateItem(ctx, &dynamodb.UpdateItemInput{
			TableName: aws.String(tableName),
			Key: map[string]types.AttributeValue{
				"pk": &types.AttributeValueMemberS{Value: currentKey},
			},
			UpdateExpression: aws.String("ADD #c :inc"),
			ExpressionAttributeNames: map[string]string{
				"#c": "count",
			},
			ExpressionAttributeValues: map[string]types.AttributeValue{
				":inc": &types.AttributeValueMemberN{Value: "1"},
			},
		})
		if err != nil {
			fmt.Println("Error incrementando DynamoDB:", err)
			respBody, _ := json.Marshal(Response{
				Message: "Error accediendo a DynamoDB",
				Error:   err.Error(),
			})
			return events.APIGatewayProxyResponse{StatusCode: 500, Body: string(respBody)}, nil
		}
	}

	// Revisar el minuto anterior
	previous := now.Add(-1 * time.Minute)
	prevKey := fmt.Sprintf("error-%04d%02d%02d%02d%02d",
		previous.Year(), previous.Month(), previous.Day(), previous.Hour(), previous.Minute())

	out, err := ddb.GetItem(ctx, &dynamodb.GetItemInput{
		TableName: aws.String(tableName),
		Key: map[string]types.AttributeValue{
			"pk": &types.AttributeValueMemberS{Value: prevKey},
		},
	})
	if err != nil {
		fmt.Println("Error leyendo DynamoDB:", err)
		respBody, _ := json.Marshal(Response{
			Message: "Error leyendo DynamoDB",
			Error:   err.Error(),
		})
		return events.APIGatewayProxyResponse{StatusCode: 500, Body: string(respBody)}, nil
	}

	// Obtener count del minuto anterior
	count := 0
	if val, ok := out.Item["count"]; ok {
		if n, ok := val.(*types.AttributeValueMemberN); ok {
			fmt.Sscanf(n.Value, "%d", &count)
		}
	}

	// Determinar nivel
	message := "Nivel 1 (full)"
	statusCode := 200
	if count >= 10 {
		statusCode = 500
		message = "Nivel 3 (mínimo)"
	} else if count >= 5 {
		statusCode = 400
		message = "Nivel 2 (degradado)"
	}

	respBody, _ := json.Marshal(Response{Message: message})
	return events.APIGatewayProxyResponse{
		StatusCode: statusCode,
		Body:       string(respBody),
	}, nil
}

// ---------------- Main ----------------
func main() {
	cfg, err := config.LoadDefaultConfig(context.Background())
	if err != nil {
		fmt.Println("ERROR cargando config AWS:", err)
		lambda.Start(func(ctx context.Context, req events.APIGatewayProxyRequest) (events.APIGatewayProxyResponse, error) {
			respBody, _ := json.Marshal(Response{
				Message: "Error inicializando AWS SDK",
				Error:   err.Error(),
			})
			return events.APIGatewayProxyResponse{StatusCode: 500, Body: string(respBody)}, nil
		})
		return
	}

	ddb = dynamodb.NewFromConfig(cfg)
	lambda.Start(handler)
}
