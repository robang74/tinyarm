package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io/fs"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"time"

	"github.com/containerd/containerd/archive"
	"github.com/containerd/platforms"
	"github.com/urfave/cli"
	layersconverter "github.com/xlabos/layers-converter"
)

const (
	defaultOutputDir   = "out"
	defaultTargetArch  = "aarch64"
	targetStagePrefix  = "vm-"
	targetStagePostfix = "-dev"
	targetDockerOS     = "linux"
)

type targetInfo struct {
	name           string
	dockerArch     string
	dockerPlatform string
	stage          string
}

func main() {
	app := cli.NewApp()
	app.Name = "layers-converter"
	app.Usage = "container image to TinyARM pack converter"
	app.UsageText = fmt.Sprintf("%s [options] image-name [output-dir]", app.Name)
	app.ArgsUsage = "image-name [output-dir]"
	app.Flags = []cli.Flag{
		cli.StringFlag{
			Name:  "assets",
			Usage: "Custom location of build assets (defaults to ./assets).",
		},
		cli.StringFlag{
			Name:  "dockerfile",
			Usage: "Custom location of Dockerfile (default: embedded to this command).",
		},
		cli.StringFlag{
			Name:  "builder",
			Usage: "Builder command to use",
			Value: "docker",
		},
		cli.StringFlag{
			Name:  "target-arch",
			Usage: "Target architecture (aarch64 or arm64).",
			Value: defaultTargetArch,
		},
		cli.StringFlag{
			Name:  "build-platform",
			Usage: "Platform the build stages run on; the guest is cross-compiled from it (default: host architecture, avoiding emulation).",
			Value: "linux/" + runtime.GOARCH,
		},
		cli.StringSliceFlag{
			Name:  "build-arg",
			Usage: "Additional build arguments",
		},
		cli.BoolFlag{
			Name:  "show-dockerfile",
			Usage: "Show default Dockerfile",
		},
		cli.StringSliceFlag{
			Name:  "extra-flag",
			Usage: "Extra flag for builders",
		},
	}
	app.Action = rootAction
	if err := app.Run(os.Args); err != nil {
		fmt.Fprintf(os.Stderr, "%+v\n", err)
		os.Exit(1)
	}
}

func rootAction(clicontext *cli.Context) error {
	if clicontext.Bool("show-dockerfile") {
		fmt.Printf("%s\n", layersconverter.Dockerfile)
		return nil
	}
	imageName := clicontext.Args().First()
	if imageName == "" {
		return fmt.Errorf("specify image name")
	}
	outputDir := clicontext.Args().Get(1)
	if outputDir == "" {
		outputDir = defaultOutputDir
	}
	target, err := parseTarget(clicontext.String("target-arch"))
	if err != nil {
		return err
	}

	builderPath, err := exec.LookPath(clicontext.String("builder"))
	if err != nil {
		return err
	}
	if err := exec.Command(builderPath, "buildx").Run(); err != nil {
		return fmt.Errorf("buildx unavailable; install docker buildx")
	}

	assetsPath := clicontext.String("assets")
	if assetsPath == "" {
		assetsPath = filepath.Join(".", "assets")
	}
	assetsPath, err = filepath.Abs(assetsPath)
	if err != nil {
		return err
	}
	if _, err := os.Stat(assetsPath); err != nil {
		return fmt.Errorf("assets path not found: %s", assetsPath)
	}
	outputDir, err = filepath.Abs(outputDir)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(outputDir, 0o755); err != nil {
		return err
	}
	tmpdir, err := os.MkdirTemp("", "layers-converter")
	if err != nil {
		return err
	}
	defer os.RemoveAll(tmpdir)
	srcImgPath := filepath.Join(tmpdir, "img")
	if err := os.Mkdir(srcImgPath, 0o755); err != nil {
		return err
	}
	if err := prepareSourceImg(builderPath, imageName, srcImgPath, target); err != nil {
		return fmt.Errorf("failed to prepare image: %w", err)
	}

	return build(builderPath, srcImgPath, assetsPath, outputDir, target, clicontext)
}

func build(builderPath, srcImgPath, assetsPath, outputDir string, target targetInfo, clicontext *cli.Context) error {
	buildxArgs := []string{
		"buildx", "build", "--progress=plain",
		"--build-arg", fmt.Sprintf("TARGETARCH=%s", target.dockerArch),
		"--build-arg", fmt.Sprintf("TARGETPLATFORM=%s", target.dockerPlatform),
		"--platform=" + clicontext.String("build-platform"),
		"--target=" + target.stage,
		"--output", fmt.Sprintf("type=local,dest=%s", outputDir),
		"--build-context", fmt.Sprintf("assets=%s", assetsPath),
	}
	var dockerfilePath string
	if o := clicontext.String("dockerfile"); o != "" {
		dockerfilePath = o
	} else {
		f, err := os.CreateTemp("", "layers-converter")
		if err != nil {
			return err
		}
		defer os.Remove(f.Name())
		if _, err := f.Write(layersconverter.Dockerfile); err != nil {
			return err
		}
		dockerfilePath = f.Name()
	}
	buildxArgs = append(buildxArgs, "-f", dockerfilePath)
	for _, a := range clicontext.StringSlice("build-arg") {
		buildxArgs = append(buildxArgs, "--build-arg", a)
	}
	buildxArgs = append(buildxArgs, clicontext.StringSlice("extra-flag")...)
	buildxArgs = append(buildxArgs, srcImgPath)
	log.Printf("buildx args: %+v\n", buildxArgs)

	cmd := exec.Command(builderPath, buildxArgs...)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	return cmd.Run()
}

func prepareSourceImg(builderPath, imgName, tmpdir string, target targetInfo) error {
	log.Printf("saving %q to %q\n", imgName, tmpdir)
	needsPull := false
	if idata, err := exec.Command(builderPath, "image", "inspect", imgName).Output(); err != nil {
		needsPull = true
	} else if target.dockerPlatform != "" {
		p, err := platforms.Parse(target.dockerPlatform)
		if err != nil {
			return fmt.Errorf("failed to parse platform %q", target.dockerPlatform)
		}
		mc := platforms.Only(p)
		inspectData := make([]map[string]interface{}, 1)
		if err := json.Unmarshal(idata, &inspectData); err != nil {
			return err
		}
		imageOS, _ := inspectData[0]["Os"].(string)
		imageArch, _ := inspectData[0]["Architecture"].(string)
		imageVariant, _ := inspectData[0]["Variant"].(string)
		if imageOS == "" {
			imageOS = targetDockerOS
		}
		imagePlatform := platforms.DefaultSpec()
		imagePlatform.OS = imageOS
		imagePlatform.Architecture = imageArch
		imagePlatform.Variant = imageVariant
		imagePlatform = platforms.Normalize(imagePlatform)
		if imagePlatform.Architecture == "" {
			log.Printf("image architecture is empty (target: %v)\n", target.name)
			needsPull = true
		} else if !mc.Match(imagePlatform) {
			log.Printf("unexpected platform %v (target: %v). Try \"--target-arch\" when specifying an architecture.\n", platforms.Format(imagePlatform), target.name)
			needsPull = true
		}
	}
	if needsPull {
		args := []string{"pull"}
		if target.dockerPlatform != "" {
			args = append(args, "--platform="+target.dockerPlatform)
		}
		args = append(args, imgName)
		log.Printf("cannot get image %q locally; pulling it from the registry...\n", imgName)
		pullCmd := exec.Command(builderPath, args...)
		pullCmd.Stdout = os.Stdout
		pullCmd.Stderr = os.Stderr
		if err := pullCmd.Run(); err != nil {
			return fmt.Errorf("failed to pull the image. Try \"--target-arch\" when specifying an architecture: %w", err)
		}
	}
	saveCmd := exec.Command(builderPath, "save", imgName)
	outR, err := saveCmd.StdoutPipe()
	if err != nil {
		return err
	}
	defer outR.Close()
	saveCmd.Stderr = os.Stderr
	if err := saveCmd.Start(); err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(context.TODO())
	defer cancel()
	if _, err := archive.Apply(ctx, tmpdir, outR, archive.WithNoSameOwner()); err != nil {
		return err
	}
	if err := saveCmd.Wait(); err != nil {
		return err
	}

	// Update timestamps so BuildKit prioritizes these over cached files.
	now := time.Now().Local()
	return filepath.Walk(tmpdir, func(p string, info fs.FileInfo, err error) error {
		return os.Chtimes(p, now, now)
	})
}

func parseTarget(input string) (targetInfo, error) {
	switch input {
	case "aarch64", "arm64":
		return newTarget("aarch64", "arm64"), nil
	case "":
		return newTarget(defaultTargetArch, "arm64"), nil
	default:
		return targetInfo{}, fmt.Errorf("unsupported target architecture %q (expected aarch64 or arm64)", input)
	}
}

func newTarget(name, dockerArch string) targetInfo {
	return targetInfo{
		name:           name,
		dockerArch:     dockerArch,
		dockerPlatform: targetDockerOS + "/" + dockerArch,
		stage:          targetStagePrefix + name + targetStagePostfix,
	}
}
