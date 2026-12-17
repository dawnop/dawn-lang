cuda_tile.module @m {
  entry @softmax_f32_large(%arg0: tile<ptr<f32>>, %arg1: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = constant <i32: 5> : tile<i32>
    %3 = constant <i32: 1> : tile<i32>
    %4 = constant <f32: -Infinity> : tile<f32>
    %5 = constant <f32: 0.0> : tile<f32>
    %6, %7 = for %8 in (%1 to %2, step %3) : tile<i32> iter_values(%9 = %4, %10 = %5) -> (tile<f32>, tile<f32>) {
      %11 = assume div_by<16>, %arg0 : tile<ptr<f32>>
      %12 = make_tensor_view %11, shape = [4, 5120], strides = [5120, 1] : tensor_view<4x5120xf32, strides=[5120, 1]>
      %13 = make_partition_view %12 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>
      %14, %15, %16 = get_tile_block_id : tile<i32>
      %17, %18 = load_view_tko weak %13[%14, %8] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
      %19 = reshape %17 : tile<1x1024xf32> -> tile<1024xf32>
      %20 = reduce %19 dim=0 identities=[-Infinity : f32] : tile<1024xf32> -> tile<f32> (%21: tile<f32>, %22: tile<f32>) {
        %23 = maxf %21, %22 : tile<f32>
        yield %23 : tile<f32>
      }
      %24 = maxf %9, %20 : tile<f32>
      %25 = subf %9, %24 rounding<nearest_even> : tile<f32>
      %26 = exp %25 : tile<f32>
      %27 = reshape %24 : tile<f32> -> tile<1x1xf32>
      %28 = broadcast %27 : tile<1x1xf32> -> tile<1x1024xf32>
      %29 = subf %17, %28 rounding<nearest_even> : tile<1x1024xf32>
      %30 = exp %29 : tile<1x1024xf32>
      %31 = reshape %30 : tile<1x1024xf32> -> tile<1024xf32>
      %32 = reduce %31 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%33: tile<f32>, %34: tile<f32>) {
        %35 = addf %33, %34 rounding<nearest_even> : tile<f32>
        yield %35 : tile<f32>
      }
      %36 = mulf %10, %26 rounding<nearest_even> : tile<f32>
      %37 = addf %36, %32 rounding<nearest_even> : tile<f32>
      continue %24, %37 : tile<f32>, tile<f32>
    }
    %38 = constant <i32: 0> : tile<i32>
    %39 = assume div_by<16>, %arg0 : tile<ptr<f32>>
    %40 = make_tensor_view %39, shape = [4, 5120], strides = [5120, 1] : tensor_view<4x5120xf32, strides=[5120, 1]>
    %41 = make_partition_view %40 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>
    %42, %43, %44 = get_tile_block_id : tile<i32>
    %45, %46 = load_view_tko weak %41[%42, %38] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %47 = reshape %6 : tile<f32> -> tile<1x1xf32>
    %48 = broadcast %47 : tile<1x1xf32> -> tile<1x1024xf32>
    %49 = subf %45, %48 rounding<nearest_even> : tile<1x1024xf32>
    %50 = exp %49 : tile<1x1024xf32>
    %51 = reshape %7 : tile<f32> -> tile<1x1xf32>
    %52 = broadcast %51 : tile<1x1xf32> -> tile<1x1024xf32>
    %53 = divf %50, %52 rounding<nearest_even> : tile<1x1024xf32>
    %54 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %55 = make_tensor_view %54, shape = [4, 5120], strides = [5120, 1] : tensor_view<4x5120xf32, strides=[5120, 1]>
    %56 = make_partition_view %55 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>
    %57, %58, %59 = get_tile_block_id : tile<i32>
    %60 = constant <i32: 8> : tile<i32>
    %61 = muli %58, %60 : tile<i32>
    %62 = store_view_tko weak %53, %56[%42, %61] token=%0 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %63 = constant <i32: 1> : tile<i32>
    %64, %65 = load_view_tko weak %41[%42, %63] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %66 = subf %64, %48 rounding<nearest_even> : tile<1x1024xf32>
    %67 = exp %66 : tile<1x1024xf32>
    %68 = divf %67, %52 rounding<nearest_even> : tile<1x1024xf32>
    %69 = constant <i32: 8> : tile<i32>
    %70 = muli %58, %69 : tile<i32>
    %71 = constant <i32: 1> : tile<i32>
    %72 = addi %70, %71 : tile<i32>
    %73 = store_view_tko weak %68, %56[%42, %72] token=%62 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %74 = constant <i32: 2> : tile<i32>
    %75, %76 = load_view_tko weak %41[%42, %74] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %77 = subf %75, %48 rounding<nearest_even> : tile<1x1024xf32>
    %78 = exp %77 : tile<1x1024xf32>
    %79 = divf %78, %52 rounding<nearest_even> : tile<1x1024xf32>
    %80 = constant <i32: 8> : tile<i32>
    %81 = muli %58, %80 : tile<i32>
    %82 = constant <i32: 2> : tile<i32>
    %83 = addi %81, %82 : tile<i32>
    %84 = store_view_tko weak %79, %56[%42, %83] token=%73 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %85 = constant <i32: 3> : tile<i32>
    %86, %87 = load_view_tko weak %41[%42, %85] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %88 = subf %86, %48 rounding<nearest_even> : tile<1x1024xf32>
    %89 = exp %88 : tile<1x1024xf32>
    %90 = divf %89, %52 rounding<nearest_even> : tile<1x1024xf32>
    %91 = constant <i32: 8> : tile<i32>
    %92 = muli %58, %91 : tile<i32>
    %93 = constant <i32: 3> : tile<i32>
    %94 = addi %92, %93 : tile<i32>
    %95 = store_view_tko weak %90, %56[%42, %94] token=%84 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %96 = constant <i32: 4> : tile<i32>
    %97, %98 = load_view_tko weak %41[%42, %96] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %99 = subf %97, %48 rounding<nearest_even> : tile<1x1024xf32>
    %100 = exp %99 : tile<1x1024xf32>
    %101 = divf %100, %52 rounding<nearest_even> : tile<1x1024xf32>
    %102 = constant <i32: 8> : tile<i32>
    %103 = muli %58, %102 : tile<i32>
    %104 = constant <i32: 4> : tile<i32>
    %105 = addi %103, %104 : tile<i32>
    %106 = store_view_tko weak %101, %56[%42, %105] token=%95 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
