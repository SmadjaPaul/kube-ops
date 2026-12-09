package conformance

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	utilyaml "k8s.io/apimachinery/pkg/util/yaml"
	k8syaml "sigs.k8s.io/yaml"

	appsetrender "github.com/argoproj/argo-cd/v3/applicationset/utils"
	appsv1 "github.com/argoproj/argo-cd/v3/pkg/apis/application/v1alpha1"
)

const (
	fixtureID            = "t-renderer-fixture"
	fixturePassword      = "fixture-only-ntfy-token"
	notificationPrefix   = "hermes-t-6e91c2a8-publisher:"
	wantedArgoExpression = notificationPrefix + "{{ \"{{ .publisher_password }}\" }}"
	wantedESOExpression  = notificationPrefix + "{{ .publisher_password }}"
)

func TestHermesApplicationSetHelmAndESOConformance(t *testing.T) {
	repoRoot := os.Getenv("KUBE_OPS_ROOT")
	if repoRoot == "" {
		t.Fatal("KUBE_OPS_ROOT must point to the kube-ops checkout")
	}
	chartPath := os.Getenv("HERMES_CHART")
	if chartPath == "" {
		t.Fatal("HERMES_CHART must point to the checksum-verified chart archive")
	}
	helmBin := os.Getenv("HELM_BIN")
	if helmBin == "" {
		t.Fatal("HELM_BIN must point to the pinned Helm executable")
	}

	manifest := filepath.Join(repoRoot, "k8s/bootstrap/argocd-root/hermes-personal-tenants-applicationset.yaml")
	contents, err := os.ReadFile(manifest)
	if err != nil {
		t.Fatal(err)
	}
	var applicationSet appsv1.ApplicationSet
	if err := k8syaml.Unmarshal(contents, &applicationSet); err != nil {
		t.Fatalf("decode deployed ApplicationSet: %v", err)
	}
	if !applicationSet.Spec.GoTemplate {
		t.Fatal("fixture expects the deployed goTemplate=true setting")
	}
	if !strings.Contains(strings.Join(applicationSet.Spec.GoTemplateOptions, ","), "missingkey=error") {
		t.Fatal("fixture expects the deployed missingkey=error setting")
	}

	params := map[string]any{
		"id":                         fixtureID,
		"agentgatewaySecretName":     "llm-hermes-" + fixtureID,
		"agentgatewaySecretProperty": "HERMES_RENDER_FIXTURE_AGENTGATEWAY_KEY",
		"dailyTokenBudget":           5_000_000,
		"managedConfigChecksum":      strings.Repeat("a", 64),
	}
	app := applicationFromTemplate(applicationSet.Spec.Template)
	renderedApp, err := (&appsetrender.Render{}).RenderTemplateParams(
		app, nil, params, applicationSet.Spec.GoTemplate, applicationSet.Spec.GoTemplateOptions,
	)
	if err != nil {
		t.Fatalf("Argo CD v3.6.3 ApplicationSet render failed: %v", err)
	}
	if got := renderedApp.Spec.Source.RepoURL; got != "https://jyje.github.io/hermes-agent-helm" {
		t.Fatalf("rendered Application chart repository drifted: got %q", got)
	}
	if got := renderedApp.Spec.Source.Chart; got != "hermes-agent" {
		t.Fatalf("rendered Application chart name drifted: got %q", got)
	}
	if got := renderedApp.Spec.Source.TargetRevision; got != "1.31.0" {
		t.Fatalf("rendered Application chart revision drifted: got %q", got)
	}
	values, err := helmValues(renderedApp)
	if err != nil {
		t.Fatal(err)
	}

	placeholder, err := notificationTemplate(values)
	if err != nil {
		t.Fatal(err)
	}
	if placeholder != wantedArgoExpression {
		t.Fatalf("Argo render changed the Helm-protected ESO expression: got %q, want %q", placeholder, wantedArgoExpression)
	}

	// Negative control: restore the old, unescaped source expression. Argo is
	// configured with missingkey=error and must reject this template because the
	// publisher password is an ESO input, not an ApplicationSet parameter.
	oldSet := deepCopyApplicationSet(t, &applicationSet)
	oldValues, err := helmValues(applicationFromTemplate(oldSet.Spec.Template))
	if err != nil {
		t.Fatal(err)
	}
	if err := setNotificationTemplate(oldValues, notificationPrefix+"{{ .publisher_password }}"); err != nil {
		t.Fatal(err)
	}
	oldApp := applicationFromTemplate(oldSet.Spec.Template)
	oldApp.Spec.Source.Helm.ValuesObject, err = rawExtension(oldValues)
	if err != nil {
		t.Fatal(err)
	}
	_, err = (&appsetrender.Render{}).RenderTemplateParams(
		oldApp, nil, params, oldSet.Spec.GoTemplate, oldSet.Spec.GoTemplateOptions,
	)
	if err == nil || !strings.Contains(err.Error(), "publisher_password") {
		t.Fatalf("old expression must fail under missingkey=error, got: %v", err)
	}

	resources := helmRender(t, helmBin, chartPath, renderedApp, values)
	assertUniqueResourcesAndESOTargets(t, resources)
	esoExpression, err := renderedNotificationTemplate(resources)
	if err != nil {
		t.Fatal(err)
	}
	if esoExpression != wantedESOExpression {
		t.Fatalf("Helm did not emit the ESO template exactly: got %q, want %q", esoExpression, wantedESOExpression)
	}
	esoBin := os.Getenv("ESO_RENDERER")
	if esoBin == "" {
		t.Fatal("ESO_RENDERER must point to the separately built ESO EngineV2 runner")
	}
	input, err := json.Marshal(map[string]any{
		"template": esoExpression,
		"fixture":  map[string]string{"publisher_password": fixturePassword},
	})
	if err != nil {
		t.Fatal(err)
	}
	esoCmd := exec.Command(esoBin)
	esoCmd.Stdin = bytes.NewReader(input)
	esoOutput, err := esoCmd.CombinedOutput()
	if err != nil {
		t.Fatalf("ESO EngineV2 v0.14.0 render failed: %v\n%s", err, esoOutput)
	}
	wantToken := notificationPrefix + fixturePassword
	if got := string(esoOutput); got != wantToken {
		t.Fatalf("ESO rendered token value mismatch: got %q", got)
	}
}

func applicationFromTemplate(template appsv1.ApplicationSetTemplate) *appsv1.Application {
	return &appsv1.Application{
		ObjectMeta: metav1.ObjectMeta{
			Name: template.Name, Namespace: template.Namespace,
			Labels: template.Labels, Annotations: template.Annotations,
			Finalizers: template.Finalizers,
		},
		Spec: template.Spec,
	}
}

func deepCopyApplicationSet(t *testing.T, in *appsv1.ApplicationSet) *appsv1.ApplicationSet {
	t.Helper()
	data, err := json.Marshal(in)
	if err != nil {
		t.Fatal(err)
	}
	var out appsv1.ApplicationSet
	if err := json.Unmarshal(data, &out); err != nil {
		t.Fatal(err)
	}
	return &out
}

func helmValues(app *appsv1.Application) (map[string]any, error) {
	if app.Spec.Source.Helm == nil || app.Spec.Source.Helm.ValuesObject == nil {
		return nil, fmt.Errorf("rendered Application has no Helm valuesObject")
	}
	var values map[string]any
	if err := json.Unmarshal(app.Spec.Source.Helm.ValuesObject.Raw, &values); err != nil {
		return nil, fmt.Errorf("decode Helm valuesObject: %w", err)
	}
	return values, nil
}

func rawExtension(values map[string]any) (*runtime.RawExtension, error) {
	data, err := json.Marshal(values)
	if err != nil {
		return nil, err
	}
	return &runtime.RawExtension{Raw: data}, nil
}

func notificationTemplate(values map[string]any) (string, error) {
	resources, ok := values["extraResources"].([]any)
	if !ok {
		return "", fmt.Errorf("extraResources missing from Helm valuesObject")
	}
	for _, value := range resources {
		resource, _ := value.(map[string]any)
		metadata, _ := resource["metadata"].(map[string]any)
		if resource["kind"] != "ExternalSecret" || metadata["name"] != "hermes-notifications" {
			continue
		}
		spec, _ := resource["spec"].(map[string]any)
		target, _ := spec["target"].(map[string]any)
		template, _ := target["template"].(map[string]any)
		data, _ := template["data"].(map[string]any)
		token, _ := data["NTFY_TOKEN"].(string)
		if token == "" {
			return "", fmt.Errorf("NTFY_TOKEN template missing from ExternalSecret/hermes-notifications")
		}
		return token, nil
	}
	return "", fmt.Errorf("ExternalSecret/hermes-notifications missing from Helm valuesObject")
}

func setNotificationTemplate(values map[string]any, replacement string) error {
	resources, ok := values["extraResources"].([]any)
	if !ok {
		return fmt.Errorf("extraResources missing from Helm valuesObject")
	}
	for _, value := range resources {
		resource, _ := value.(map[string]any)
		metadata, _ := resource["metadata"].(map[string]any)
		if resource["kind"] != "ExternalSecret" || metadata["name"] != "hermes-notifications" {
			continue
		}
		spec := resource["spec"].(map[string]any)
		target := spec["target"].(map[string]any)
		template := target["template"].(map[string]any)
		data := template["data"].(map[string]any)
		data["NTFY_TOKEN"] = replacement
		return nil
	}
	return fmt.Errorf("ExternalSecret/hermes-notifications missing from Helm valuesObject")
}

func helmRender(t *testing.T, helmBin, chartPath string, app *appsv1.Application, values map[string]any) []map[string]any {
	t.Helper()
	tmp := t.TempDir()
	valuesPath := filepath.Join(tmp, "values.json")
	encoded, err := json.Marshal(values)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(valuesPath, encoded, 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(helmBin, "template", "hermes", chartPath, "--namespace", app.Spec.Destination.Namespace, "--values", valuesPath)
	output, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("Helm chart render failed: %v\n%s", err, output)
	}

	var resources []map[string]any
	decoder := utilyaml.NewYAMLOrJSONDecoder(bytes.NewReader(output), 4096)
	for {
		var resource map[string]any
		if err := decoder.Decode(&resource); err == io.EOF {
			break
		} else if err != nil {
			t.Fatalf("decode Helm resource document: %v", err)
		}
		if len(resource) > 0 {
			resources = append(resources, resource)
		}
	}
	if len(resources) == 0 {
		t.Fatal("Helm rendered no resources")
	}
	return resources
}

func renderedNotificationTemplate(resources []map[string]any) (string, error) {
	for _, resource := range resources {
		metadata, _ := resource["metadata"].(map[string]any)
		if resource["kind"] != "ExternalSecret" || metadata["name"] != "hermes-notifications" {
			continue
		}
		spec, _ := resource["spec"].(map[string]any)
		target, _ := spec["target"].(map[string]any)
		template, _ := target["template"].(map[string]any)
		data, _ := template["data"].(map[string]any)
		token, _ := data["NTFY_TOKEN"].(string)
		if token == "" {
			return "", fmt.Errorf("Helm output ExternalSecret/hermes-notifications has no NTFY_TOKEN")
		}
		return token, nil
	}
	return "", fmt.Errorf("Helm output has no ExternalSecret/hermes-notifications")
}

func assertUniqueResourcesAndESOTargets(t *testing.T, resources []map[string]any) {
	t.Helper()
	identities := map[string]bool{}
	esoTargets := map[string]bool{}
	var pvcNames []string
	var externalSecretCount int
	for _, resource := range resources {
		metadata, _ := resource["metadata"].(map[string]any)
		apiVersion, _ := resource["apiVersion"].(string)
		kind, _ := resource["kind"].(string)
		name, _ := metadata["name"].(string)
		namespace, _ := metadata["namespace"].(string)
		group := ""
		if parts := strings.SplitN(apiVersion, "/", 2); len(parts) == 2 {
			group = parts[0]
		}
		identity := strings.Join([]string{group, apiVersion, kind, namespace, name}, "/")
		if identities[identity] {
			t.Errorf("duplicate Kubernetes identity: %s", identity)
		}
		identities[identity] = true
		if kind == "PersistentVolumeClaim" && name == "hermes-data" {
			pvcNames = append(pvcNames, name)
		}
		if kind != "ExternalSecret" || group != "external-secrets.io" {
			continue
		}
		externalSecretCount++
		spec, _ := resource["spec"].(map[string]any)
		target, _ := spec["target"].(map[string]any)
		targetName, _ := target["name"].(string)
		if targetName == "" {
			t.Errorf("ExternalSecret/%s has no target name", name)
		}
		if esoTargets[targetName] {
			t.Errorf("duplicate ExternalSecret target: %s", targetName)
		}
		esoTargets[targetName] = true
	}
	if len(pvcNames) != 1 {
		t.Errorf("expected one hermes-data PVC in chart render, got %d", len(pvcNames))
	}
	if externalSecretCount != 2 {
		t.Errorf("expected two ExternalSecrets, got %d", externalSecretCount)
	}
	if len(esoTargets) != 2 || !esoTargets["hermes-runtime"] || !esoTargets["hermes-notifications"] {
		t.Errorf("expected distinct ESO targets hermes-runtime and hermes-notifications, got %v", esoTargets)
	}
}
