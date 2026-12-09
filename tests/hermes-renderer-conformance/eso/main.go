package main

import (
	"encoding/json"
	"fmt"
	"os"

	esapi "github.com/external-secrets/external-secrets/apis/externalsecrets/v1beta1"
	esv2 "github.com/external-secrets/external-secrets/pkg/template/v2"
	corev1 "k8s.io/api/core/v1"
)

type request struct {
	Template string            `json:"template"`
	Fixture  map[string]string `json:"fixture"`
}

func main() {
	var input request
	if err := json.NewDecoder(os.Stdin).Decode(&input); err != nil {
		fail(err)
	}
	data := make(map[string][]byte, len(input.Fixture))
	for key, value := range input.Fixture {
		data[key] = []byte(value)
	}
	secret := &corev1.Secret{}
	err := esv2.Execute(
		map[string][]byte{"NTFY_TOKEN": []byte(input.Template)},
		data,
		esapi.TemplateScopeValues,
		esapi.TemplateTargetData,
		secret,
	)
	if err != nil {
		fail(err)
	}
	if _, err := os.Stdout.Write(secret.Data["NTFY_TOKEN"]); err != nil {
		fail(err)
	}
}

func fail(err error) {
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}
