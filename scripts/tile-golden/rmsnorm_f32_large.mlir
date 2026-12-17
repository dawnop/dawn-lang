cuda_tile.module @m {
  entry @rmsnorm_f32_large(%arg0: tile<ptr<f32>>, %arg1: tile<ptr<f32>>, %arg2: tile<f32>, %arg3: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = constant <i32: 5> : tile<i32>
    %3 = constant <i32: 1> : tile<i32>
    %4 = constant <f32: 0.0> : tile<f32>
    %5 = for %6 in (%1 to %2, step %3) : tile<i32> iter_values(%7 = %4) -> (tile<f32>) {
      %8 = assume div_by<16>, %arg0 : tile<ptr<f32>>
      %9 = make_tensor_view %8, shape = [4, 5120], strides = [5120, 1] : tensor_view<4x5120xf32, strides=[5120, 1]>
      %10 = make_partition_view %9 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>
      %11, %12, %13 = get_tile_block_id : tile<i32>
      %14, %15 = load_view_tko weak %10[%11, %6] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
      %16 = mulf %14, %14 rounding<nearest_even> : tile<1x1024xf32>
      %17 = reshape %16 : tile<1x1024xf32> -> tile<1024xf32>
      %18 = reduce %17 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%19: tile<f32>, %20: tile<f32>) {
        %21 = addf %19, %20 rounding<nearest_even> : tile<f32>
        yield %21 : tile<f32>
      }
      %22 = addf %7, %18 rounding<nearest_even> : tile<f32>
      continue %22 : tile<f32>
    }
    %23 = constant <f32: 5120.0> : tile<f32>
    %24 = divf %5, %23 rounding<nearest_even> : tile<f32>
    %25 = addf %24, %arg2 rounding<nearest_even> : tile<f32>
    %26 = sqrt %25 rounding<nearest_even> : tile<f32>
    %27 = constant <i32: 0> : tile<i32>
    %28 = constant <i32: 0> : tile<i32>
    %29 = assume div_by<16>, %arg0 : tile<ptr<f32>>
    %30 = make_tensor_view %29, shape = [4, 5120], strides = [5120, 1] : tensor_view<4x5120xf32, strides=[5120, 1]>
    %31 = make_partition_view %30 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>
    %32, %33, %34 = get_tile_block_id : tile<i32>
    %35, %36 = load_view_tko weak %31[%32, %28] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %37 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %38 = make_tensor_view %37, shape = [1, 5120], strides = [5120, 1] : tensor_view<1x5120xf32, strides=[5120, 1]>
    %39 = make_partition_view %38 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>
    %40, %41 = load_view_tko weak %39[%27, %28] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %42 = reshape %26 : tile<f32> -> tile<1x1xf32>
    %43 = broadcast %42 : tile<1x1xf32> -> tile<1x1024xf32>
    %44 = divf %35, %43 rounding<nearest_even> : tile<1x1024xf32>
    %45 = mulf %44, %40 rounding<nearest_even> : tile<1x1024xf32>
    %46 = assume div_by<16>, %arg3 : tile<ptr<f32>>
    %47 = make_tensor_view %46, shape = [4, 5120], strides = [5120, 1] : tensor_view<4x5120xf32, strides=[5120, 1]>
    %48 = make_partition_view %47 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>
    %49, %50, %51 = get_tile_block_id : tile<i32>
    %52 = constant <i32: 8> : tile<i32>
    %53 = muli %50, %52 : tile<i32>
    %54 = store_view_tko weak %45, %48[%32, %53] token=%0 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %55 = constant <i32: 1> : tile<i32>
    %56, %57 = load_view_tko weak %31[%32, %55] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %58, %59 = load_view_tko weak %39[%27, %55] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %60 = divf %56, %43 rounding<nearest_even> : tile<1x1024xf32>
    %61 = mulf %60, %58 rounding<nearest_even> : tile<1x1024xf32>
    %62 = constant <i32: 8> : tile<i32>
    %63 = muli %50, %62 : tile<i32>
    %64 = constant <i32: 1> : tile<i32>
    %65 = addi %63, %64 : tile<i32>
    %66 = store_view_tko weak %61, %48[%32, %65] token=%54 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %67 = constant <i32: 2> : tile<i32>
    %68, %69 = load_view_tko weak %31[%32, %67] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %70, %71 = load_view_tko weak %39[%27, %67] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %72 = divf %68, %43 rounding<nearest_even> : tile<1x1024xf32>
    %73 = mulf %72, %70 rounding<nearest_even> : tile<1x1024xf32>
    %74 = constant <i32: 8> : tile<i32>
    %75 = muli %50, %74 : tile<i32>
    %76 = constant <i32: 2> : tile<i32>
    %77 = addi %75, %76 : tile<i32>
    %78 = store_view_tko weak %73, %48[%32, %77] token=%66 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %79 = constant <i32: 3> : tile<i32>
    %80, %81 = load_view_tko weak %31[%32, %79] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %82, %83 = load_view_tko weak %39[%27, %79] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %84 = divf %80, %43 rounding<nearest_even> : tile<1x1024xf32>
    %85 = mulf %84, %82 rounding<nearest_even> : tile<1x1024xf32>
    %86 = constant <i32: 8> : tile<i32>
    %87 = muli %50, %86 : tile<i32>
    %88 = constant <i32: 3> : tile<i32>
    %89 = addi %87, %88 : tile<i32>
    %90 = store_view_tko weak %85, %48[%32, %89] token=%78 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %91 = constant <i32: 4> : tile<i32>
    %92, %93 = load_view_tko weak %31[%32, %91] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %94, %95 = load_view_tko weak %39[%27, %91] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %96 = divf %92, %43 rounding<nearest_even> : tile<1x1024xf32>
    %97 = mulf %96, %94 rounding<nearest_even> : tile<1x1024xf32>
    %98 = constant <i32: 8> : tile<i32>
    %99 = muli %50, %98 : tile<i32>
    %100 = constant <i32: 4> : tile<i32>
    %101 = addi %99, %100 : tile<i32>
    %102 = store_view_tko weak %97, %48[%32, %101] token=%90 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
