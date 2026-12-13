package main

import (
	"context"
	"os"

	"github.com/aws/aws-lambda-go/lambda"
)

type response struct {
	StatusCode  int    `json:"statusCode"`
	Message     string `json:"message"`
	Environment string `json:"environment"`
}

func handler(ctx context.Context, event map[string]any) (response, error) {
	return response{StatusCode: 200, Message: "hello", Environment: os.Getenv("ENVIRONMENT")}, nil
}

func main() {
	lambda.Start(handler)
}
